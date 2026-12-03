# ix-claude-plugin
> For the canonical Ix operating model (command taxonomy, routing, fallback behavior),
> see `skills/shared.md`. This file covers contributing to ix-claude-plugin specifically.

This repo is the Claude Code plugin for [Ix Memory](https://github.com/ix-infrastructure/Ix). When working in this repo, use `ix` commands to navigate it just like any other codebase.
This repo contains shipped skills, hook scripts, tests, and marketplace metadata.

## Cognitive Model
Claude + Ix operates as a three-layer system:
```text
Ix Graph        = structured memory
Claude          = reasoning engine
Skills / Agents = task abstractions over the graph
```
The plugin exists to make that model usable inside Claude Code through install-time
teaching, opt-in hook-driven context injection, and higher-level reasoning skills.

## Repo Structure
```text
skills/
  shared.md                  canonical install-time Ix model
  ix-understand/             architecture mental model
  ix-investigate/            symbol deep dive
  ix-impact/                 pre-edit blast radius
  ix-plan/                   risk-ordered change planning
  ix-debug/                  bug investigation
  ix-architecture/           design health audit
  ix-docs/                   narrative-first documentation
  */*-brief.md               role briefs a skill hands to ix-explorer
agents/
  ix-explorer.md             the one agent
hooks/
  hooks.json                 active Claude Code hook registry
  ix-briefing.sh             prompt-time session context (off unless IX_CLAUDE_HINTS=on)
  ix-annotate.sh             visible attribution / briefing annotation (off unless IX_CLAUDE_HINTS=on)
  ix-intercept.sh            Grep / Glob interception (off unless IX_GREP_INTERCEPT=on)
  ix-bash.sh                 grep / rg detection inside Bash commands (off unless IX_GREP_INTERCEPT=on)
  ix-pre-edit.sh             pre-edit impact warning (off unless IX_PRE_EDIT_GATE=on)
  ix-ingest.sh               post-edit guarded root-map request
  ix-dependents.sh           post-edit dependents of the changed symbols (ix hook; off unless IX_EDIT_DEPENDENTS=on)
  ix-map.sh                  async Stop-time guarded root-map request
  ix-lib.sh, ix-errors.sh, ix-ledger.sh, ix-report.sh, lib/index.sh
  lib/timing.sh              IX_DEBUG_LOG EXIT line; lib/bash-write.sh: can a Bash line write?
tests/
  test_hooks.sh              integration harness
  test_real_ix.sh            hooks against a real, released ix (CI job real-ix)
  bench_hooks.sh             median ms per hook on a representative payload
  mock-ix.sh                 ix CLI stub
  fixtures/                  hook inputs and expected outputs
.claude-plugin/
  plugin.json                plugin manifest
  marketplace.json           marketplace metadata
```
Active hooks are defined by `hooks/hooks.json`: briefing on prompt submit,
intercept for `Grep|Glob`, bash interception for `Bash`, pre-edit warnings for
edits, ingest and dependents on post-edit, and annotate plus the map refresh on
`Stop`. By default only ingest and the `Stop` map refresh do anything: both are
async and print nothing.

## Skills
Each skill is a reasoning protocol, not a command alias. It should choose the
cheapest path that answers the user's question and stop once enough evidence exists.

Required frontmatter:
```markdown
---
name: ix-<name>
description: <one-line description>
argument-hint: <placeholder shown in slash-command UI>
---
```

Good skill properties:
- Phased workflow with explicit stop conditions
- Graph-first structure; source reads only as a late fallback
- Risk-scaled depth rather than fixed command sequences
- Structured output focused on findings, confidence, and next step
- Clear delegation rules when an agent is warranted

Avoid one-to-one CLI wrappers, default full-file reads, raw JSON dumps, and
exhaustive fixed query lists that ignore task complexity.

When adding or changing a skill:
1. Update the relevant `skills/ix-*/SKILL.md`.
2. Keep universal Ix doctrine in `skills/shared.md`, not here.
3. Add the skill to the `skills/shared.md` table if it is user-facing.
4. Check whether docs or marketplace metadata mention the skill.
5. Keep `disable-model-invocation: true` in its frontmatter. Skills are slash
   commands a person types; a model-visible skill's description is sent with
   every model call. CI fails a skill without it.

## Agents
The repo ships one agent, `ix-explorer` (graph-first exploration). Every
agent's description is sent with every model call, so keep it to one short
sentence and do not add agents lightly; CI fails on any agent besides
`ix-explorer`.

A skill that delegates launches `ix-explorer` and starts its prompt with a role
brief, a file beside the skill that the agent reads first:
- `skills/ix-understand/system-explorer-brief.md` — architecture and subsystem
  mental models (also used by `ix-docs`)
- `skills/ix-debug/bug-investigator-brief.md` — root-cause analysis from symptoms
- `skills/ix-plan/refactor-planner-brief.md` — safe sequencing for risky refactors
- `skills/ix-architecture/architecture-auditor-brief.md` — structural health
  analysis and improvements

Keep briefs complementary to the skills. Skills decide when to delegate; the
agent does the heavier exploration or synthesis once invoked.

## Contributing Notes
Hook work:
- Start with `hooks/hooks.json` to verify which hooks are actually active.
- Put reusable logic in `hooks/ix-lib.sh` or `hooks/lib/index.sh`, not inline everywhere.
- Keep hook output short and attributable; these paths are latency-sensitive.
- Every `hooks/*.sh` is registered in `hooks/hooks.json`, a library the hooks source, or a documented command-line helper (`ix-report.sh`); delete a hook you unregister (git history keeps it). `tests/test_hooks.sh` ("hook registry") enforces this, and that every env default in `hooks/lib/index.sh` is read by a hook.
- Nothing the plugin prints by default reaches the model. A hook that adds context,
  shows the person a message or holds up a tool call is off by default behind a
  switch (`IX_CLAUDE_HINTS` for the briefing and annotate, one per hook for the
  others) and exits on its first lines when off, before reading stdin, jq or the
  library. Async hooks print nothing: Claude Code hands an async hook's
  `systemMessage` and `additionalContext` to the model on its next turn.
- Hook output must be something Claude Code reads: context goes in
  `hookSpecificOutput.additionalContext` with `hookEventName` set to the firing event
  (a top-level `additionalContext` is ignored). Never emit `permissionDecision: "allow"`
  (it skips the user's permission prompt), and never give a Stop hook
  `additionalContext` (it makes the model take another turn). The test harness checks
  every hook run against this.
- Switch defaults live in `hooks/lib/index.sh`; per-call timeouts are
  `${IX_*_TIMEOUT:-N}` at the call site. Every cache lives in the per-user `IX_STATE_DIR`
  (`hooks/ix-lib.sh`), never at a fixed name in a shared `/tmp`.
- Failures go to a local error ledger via `ix_capture_async` (`hooks/ix-errors.sh`,
  `~/.local/share/ix/plugin/errors/errors.jsonl`, secrets redacted, nothing sent out;
  `IX_ERROR_MODE=off` disables it). `bash hooks/ix-report.sh` shows the latest entries.

Testing:
- Run `bash tests/test_hooks.sh` after hook changes.
- The harness uses `tests/mock-ix.sh` and fixture JSON to validate behavior without a live ix server.
- `bash tests/test_real_ix.sh` runs the hooks against the real `ix` first on PATH, with no backend; CI pins the release. It fails when a hook uses a flag that CLI lacks.
- Prefer targeted fixture additions over broad test rewrites when adjusting one hook path.

Manual checks:
- Match the active path rather than a no-op path.
- Grep / Glob behavior lives in `ix-intercept.sh`; shell `grep` / `rg` behavior lives in `ix-bash.sh`.
- Stop-time behavior is split between `ix-map.sh` and `ix-annotate.sh`.

Docs and metadata:
- `skills/shared.md` is the portable user-facing mental model.
- `CLAUDE.md` is repo-local contributor guidance.
- `README.md` is the user document and owns the hook table; `CHANGELOG.md` records changes under Unreleased.
- Everything in the repo root ships with the plugin, so keep design notes and task
  breakdowns out of the repo; `bash tests/test_hooks.sh` fails on any other root `*.md`,
  and on a doc that names an `IX_*` switch or `ix-*.sh` hook the code does not have.
- `.claude-plugin/plugin.json` carries plugin identity and version.
- `.claude-plugin/marketplace.json` carries marketplace-facing metadata.

## Practical Workflow
For most repo changes:
1. Confirm the active behavior in `hooks/hooks.json`, tests, and the relevant skill or hook file.
2. Make the smallest coherent edit in the shipped asset.
3. Run the narrowest useful verification, usually `bash tests/test_hooks.sh` for hook work.
4. Update nearby docs only where they describe the changed behavior.

If guidance here conflicts with `skills/shared.md`, treat `skills/shared.md` as
the canonical Ix usage model and keep this file focused on maintaining the plugin.
