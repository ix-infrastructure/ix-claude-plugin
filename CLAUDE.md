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
teaching, hook-driven context injection, and higher-level reasoning skills.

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
  */*-brief.md               role briefs a skill hands to a general-purpose subagent
  explorer-rules.md          graph-first rules every role brief points to first
hooks/
  hooks.json                 active Claude Code hook registry
  ix-briefing.sh             first-prompt starting points; Pro briefing (IX_CLAUDE_HINTS=on) and attribution instruction (IX_ANNOTATE_MODE) opt-in
  ix-annotate.sh             Stop summary for the person (off unless IX_ANNOTATE_MODE is set)
  ix-intercept.sh            Grep / Glob interception (not registered; opt-in by hand, IX_GREP_INTERCEPT=on)
  ix-bash.sh                 grep / rg detection inside Bash commands (not registered; opt-in by hand, IX_GREP_INTERCEPT=on)
  ix-pre-edit.sh             pre-edit impact warning (not registered; opt-in by hand, IX_PRE_EDIT_GATE=on)
  ix-ingest.sh               post-edit guarded root-map request
  ix-dependents.sh           post-edit dependents of the changed symbols (ix hook; off unless IX_EDIT_DEPENDENTS=on)
  ix-test-output.sh          Bash: long test output replaced by Ix's compacted version (ix hook claude-test-output; IX_TEST_OUTPUT=off)
  ix-stop.sh                 Stop: call sites still using the old form of a change (ix hook claude-stop; off unless IX_STOP_MODE=block|context)
  ix-map.sh                  async Stop-time guarded root-map request
  ix-lib.sh, ix-errors.sh, ix-ledger.sh, ix-report.sh, lib/index.sh
  lib/timing.sh              IX_DEBUG_LOG EXIT line; lib/bash-write.sh: can a Bash line write?
  lib/capabilities.sh        does this ix have an `ix hook` subcommand? (`ix capabilities`, cached per session)
tests/
  test_hooks.sh              integration harness
  prefix_budget.sh           static guard: no agents, hidden skills, no MCP, no SessionStart (CI step)
  test_real_ix.sh            hooks against a real, released ix (CI job real-ix)
  bench_hooks.sh             median ms per hook on a representative payload
  mock-ix.sh                 ix CLI stub
  fixtures/                  hook inputs and expected outputs
.claude-plugin/
  plugin.json                plugin manifest
  marketplace.json           marketplace metadata
```
Active hooks are defined by `hooks/hooks.json`: briefing on prompt submit,
ingest and dependents on post-edit, test-output compaction after Bash,
annotate, the guarded map refresh and the unresolved-change check on `Stop`.
A hook that wraps an `ix hook` subcommand newer than the released CLIs checks
`ix capabilities` first (`hooks/lib/capabilities.sh`) and stays silent, with no
process after the first call of a session, on a CLI without it. The PreToolUse hooks (`ix-intercept.sh`, `ix-bash.sh`, `ix-pre-edit.sh`)
are not registered; users register them by hand (README, "Opt-in hooks").

## Output contract
Rules for every hook and every shipped asset. `tests/prefix_budget.sh` and the
"zero prefix by default" section of `tests/test_hooks.sh` enforce them.

1. **Zero prefix by default.** No SessionStart text, no per-prompt
   instruction, no MCP tools, no model-visible skill or agent descriptions.
   With Ix installed, mapped and healthy, the model's input for a session where
   Ix has nothing confident to say is the same as without the plugin. The one
   default-on output is the first prompt's starting points, and only when Ix
   trusts some.
2. **Silent unless confident.** A hook prints nothing when Ix has no confident
   answer, is ambiguous, failed, timed out, or the backend is down; when the
   project isn't mapped; when ix is missing or too old. No "impact not
   checked", "did you mean" or "ix not found" text to the model.
3. **Replace, don't append.** Where Ix's version of a tool result is shorter and
   still sufficient, a hook replaces the result (PostToolUse
   `hookSpecificOutput.updatedToolOutput`), never longer than the original;
   if it can't, it prints nothing.
4. **Appending only for facts the tool result can't contain** (dependents not
   yet touched, unresolved changes at Stop), and only behind an opt-in switch,
   when Ix is confident, under a hard cap (~300 tokens), each fact once per
   session.
5. **No async `systemMessage`.** An async hook prints nothing at all: Claude
   Code hands its `systemMessage` to the model. Async hooks set
   `IX_HOOK_ASYNC=1` before `ix_health_check`.
6. **Background work stays on.** The automatic map after writes and at Stop
   prints nothing and costs no tokens.
7. **Off means no process.** A switched-off hook exits before reading stdin or
   starting `ix`, `git` or `jq`.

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

## Subagents
The repo ships no agent: every agent's description is sent with every model
call. `tests/prefix_budget.sh` (a CI step) fails on any file under `agents/`.

A skill that delegates starts a general-purpose subagent (Agent tool,
`subagent_type: "general-purpose"`) and starts its prompt with a role brief, a
file beside the skill that the subagent reads first. Each brief sends it to
`skills/explorer-rules.md` (the graph-first rules) before its own steps:
- `skills/ix-understand/system-explorer-brief.md` — architecture and subsystem
  mental models (also used by `ix-docs`)
- `skills/ix-debug/bug-investigator-brief.md` — root-cause analysis from symptoms
- `skills/ix-plan/refactor-planner-brief.md` — safe sequencing for risky refactors
- `skills/ix-architecture/architecture-auditor-brief.md` — structural health
  analysis and improvements

Keep briefs complementary to the skills. Skills decide when to delegate; the
subagent does the heavier exploration or synthesis once invoked.

## Contributing Notes
Hook work:
- Start with `hooks/hooks.json` to verify which hooks are actually active.
- Put reusable logic in `hooks/ix-lib.sh` or `hooks/lib/index.sh`, not inline everywhere.
- Keep hook output short and attributable; these paths are latency-sensitive.
- Every `hooks/*.sh` is registered in `hooks/hooks.json`, a library the hooks source, a documented command-line helper (`ix-report.sh`), or one of the opt-in hooks users register by hand (`ix-intercept.sh`, `ix-bash.sh`, `ix-pre-edit.sh`, README "Opt-in hooks"); otherwise delete a hook you unregister (git history keeps it). `tests/test_hooks.sh` ("hook registry") enforces this, and that every env default in `hooks/lib/index.sh` is read by a hook.
- Hook output must be something Claude Code reads: context goes in
  `hookSpecificOutput.additionalContext` with `hookEventName` set to the firing event
  (a top-level `additionalContext` is ignored). Never emit `permissionDecision: "allow"`
  (it skips the user's permission prompt), and never give a Stop hook
  `additionalContext` (it makes the model take another turn), except `ix-stop.sh`
  when the person sets `IX_STOP_MODE=context`. The test harness checks every hook
  run against this.
- Switch defaults live in `hooks/lib/index.sh`; per-call timeouts are
  `${IX_*_TIMEOUT:-N}` at the call site. Every cache lives in the per-user `IX_STATE_DIR`
  (`hooks/ix-lib.sh`), never at a fixed name in a shared `/tmp`.
- Failures go to a local error ledger via `ix_capture_async` (`hooks/ix-errors.sh`,
  `~/.local/share/ix/plugin/errors/errors.jsonl`, secrets redacted, nothing sent out;
  `IX_ERROR_MODE=off` disables it). `bash hooks/ix-report.sh` shows the latest entries.

Testing:
- Run `bash tests/test_hooks.sh` after hook changes, and `bash tests/prefix_budget.sh` after changing skills, agents, manifests or `hooks/hooks.json`.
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
