# ix-claude-plugin

[![Sponsor](https://img.shields.io/badge/sponsor-%E2%9D%A4-db61a2)](https://github.com/sponsors/ix-infrastructure)

A Claude Code plugin that turns Claude into a **graph-reasoning engineering agent** using [Ix Memory](https://github.com/ix-infrastructure/Ix) as its structured memory backend.

Claude + Ix = reasoning engine + persistent code knowledge graph. Skills are cognitive abstractions (not CLI wrappers) that minimize token usage and maximize accuracy.

## Installation

```
/plugin marketplace add ix-infrastructure/ix-claude-plugin
/plugin install ix-memory
```

Restart Claude Code after installing.

After install, the plugin adds nothing to Claude's context by default except one thing: on a session's first task-sized prompt, the files Ix trusts as starting points for the task, and nothing when it trusts none. No agent or skill description, MCP tool, session-start text or per-prompt instruction is in the model's input, so a session where Ix has nothing confident to say costs the same as one without the plugin. Everything else is opt-in (see [Automatic hooks](#automatic-hooks)); the skills are slash commands you type.

## Requirements

- [Ix Memory](https://github.com/ix-infrastructure/Ix) installed and running (`ix status` returns ok)
- `jq` in PATH
- `ripgrep` (`rg`) in PATH

```bash
# Ubuntu/Debian
sudo apt install jq ripgrep

# macOS
brew install jq ripgrep
```

**Ix Pro** is optional. All skills and hooks work with basic Ix. With `IX_CLAUDE_HINTS=on`, Pro adds session briefing injection (goals, bugs, decisions) via the `ix-briefing.sh` hook.

## Skills

High-level cognitive skills — each one infers intent, orchestrates multiple graph queries, and synthesizes output. None are CLI aliases.

| Skill | What it does | Key rule |
|-------|-------------|----------|
| `/ix-understand [target]` | Build a mental model of a system or the whole repo | Graph only — no source reads |
| `/ix-investigate <symbol>` | Deep dive: what it is, how it connects, execution path | Graph first, one symbol read max |
| `/ix-impact <target>` | Change risk: blast radius, affected systems, test targets | Depth scales with risk level |
| `/ix-plan <targets...>` | Risk-ordered implementation plan for a set of changes | Parallel impact, finds shared dependents |
| `/ix-debug <symptom>` | Root cause analysis from symptom to candidates | Targeted reads at suspects only |
| `/ix-architecture [scope]` | Design health: coupling, smells, hotspots | Graph only — never reads source |
| `/ix-docs <target> [--full] [--style narrative|reference|hybrid] [--split] [--single-doc] [--out <path>]` | Generate narrative-first system documentation with a selective reference layer | Default is onboarding-focused; `--full --style hybrid` gives the deepest coverage |

All skills fall back gracefully when ix is unavailable.

Skills are slash commands you type. They are hidden from the model (`disable-model-invocation: true`), so Claude does not start one by itself, and their descriptions are not sent with every model call.

## Subagents

The plugin ships no agent: Claude Code lists every agent's description in every model call. Skills that delegate deeper work start a general-purpose subagent whose prompt names a role brief beside the skill; each brief first points it to `skills/explorer-rules.md`, the graph-first exploration rules.

| Skill | Role brief | Purpose |
|-------|-----------|---------|
| `/ix-understand`, `/ix-docs` | `skills/ix-understand/system-explorer-brief.md` | Full architectural model of a codebase or region |
| `/ix-debug` | `skills/ix-debug/bug-investigator-brief.md` | Investigation from symptom to root cause candidates |
| `/ix-plan` | `skills/ix-plan/refactor-planner-brief.md` | Blast radius + safe change sequencing for refactors |
| `/ix-architecture` | `skills/ix-architecture/architecture-auditor-brief.md` | Full structural health report with ranked improvements |

## Automatic hooks

| Trigger | Hook | Default | Effect |
|---------|------|---------|--------|
| User sends any prompt | `UserPromptSubmit` → `ix-briefing.sh` | on (starting points only) | On a session's first task-sized prompt, the files Ix trusts as starting points for it (`ix context --from-issue - --lean`), and nothing when Ix trusts none, fails or is slow; `IX_ISSUE_START=off` to disable. `IX_BRIEFING_TOOL_HINT=on` ends those starting points with one line naming `ix callers` / `ix impact` / `ix locate`. Opt-in: `IX_CLAUDE_HINTS=on` adds the Ix Pro session briefing (goals, bugs, decisions) once per 10 min when any are on record; `IX_ANNOTATE_MODE=brief` with `IX_ANNOTATE_CHANNEL=modelSuffix` (or `both`) asks Claude to append a short final `Ix` section, only on a prompt that carries `[ix]` lines or follows a turn where a hook sent some |
| Claude runs `Grep` or `Glob` | `PreToolUse` → `ix-intercept.sh` | not registered; [register by hand](#opt-in-hooks), then `IX_GREP_INTERCEPT=on` (or `IX_BLOCK_ON_HIGH_CONFIDENCE=1`) | Grep naming one definition: where it is defined and its callers at their call sites (`ix locate` + `ix callers`), else silent. Glob with a path: `ix inventory`. When on, costs `ix locate` (+ `ix callers` on a match) before every symbol-like Grep (`ix text` only when `IX_BLOCK_ON_HIGH_CONFIDENCE=1` denies it) and `ix inventory` before most Globs with a path; it rarely names something the search does not find itself |
| Claude runs `Bash` with grep/rg | `PreToolUse` → `ix-bash.sh` | not registered; [register by hand](#opt-in-hooks), then `IX_GREP_INTERCEPT=on` | Extracts the pattern; if it names one definition, adds where it is defined and its callers, else silent. When on, costs one `ix locate` before every shell grep |
| Claude edits a file | `PreToolUse` → `ix-pre-edit.sh` | not registered; [register by hand](#opt-in-hooks), then `IX_PRE_EDIT_GATE=on` | Runs `ix impact` before the edit and warns when the file has many dependents (a count and a risk level). When on, costs one `ix impact` before every edit |
| Claude edits a file | `PostToolUse` → `ix-ingest.sh` (async) | on | Requests the guarded root map (below); never maps the single file |
| Claude edits, by tool or through `Bash` | `PostToolUse` → `ix-dependents.sh` | off: `IX_EDIT_DEPENDENTS=on` | `ix hook claude-post-edit` (Ix CLI 0.12.1+): from the working tree's diff, the callers, importers and tests of each symbol the edit changed, once per session. When on, costs one `ix hook` after every edit and after every Bash command that may write; a Bash command that can only read (`cat`, `ls`, `git diff`, ...) skips it, except right after a report (`IX_BASH_EDIT_CLASSIFIER=off` runs it after every Bash command). Ix's own switches for this report (`IX_HOOK_REPORT`, `IX_HOOK_TESTS`, on CLIs that have them) reach `ix hook` unchanged from the environment |
| Claude runs `Bash` | `PostToolUse` → `ix-test-output.sh` | on, for an Ix CLI with `ix hook claude-test-output` | When the command was a test run with long output, replaces the output Claude reads with Ix's shorter version: the failing tests, their messages, the project's own stack frames, the summary and the path of the full saved log. Nothing is added; the replacement is never longer than the output. Output of at most `IX_TEST_OUTPUT_MIN_CHARS` (default 4000) never reaches ix. `IX_TEST_OUTPUT=off` to disable |
| Claude finishes responding | `Stop` → `ix-annotate.sh` | off: `IX_ANNOTATE_MODE=brief` | Shows you (`systemMessage`, not the model) a factual summary of how ix helped on that turn, on non-`modelSuffix` channels |
| Claude finishes responding | `Stop` → `ix-map.sh` (async) | on | Guarded `ix map <root> --silent`: git root of the session's cwd (not `$HOME`), already-mapped projects only, debounced per root, detached |
| Claude finishes responding | `Stop` → `ix-stop.sh` | off: `IX_STOP_MODE=block` (or `context`), for an Ix CLI with `ix hook claude-stop` | Ix re-checks the working tree's diff and, when it is confident that call sites still use the old form of something Claude changed (a removed or renamed definition, a changed signature or type), lists them (about 300 tokens at most). `block` keeps Claude going for one more turn with the list; `context` hands it over as Stop context. Never while Claude is already continuing from a Stop hook, and at most twice per session |

The hooks that are off by default block the tool call while they run, and what they say rarely changes what Claude does next. Off, each exits on its first lines (no ix call, no jq, nothing printed). To turn one back on, set its switch in the environment Claude Code starts in, e.g. `export IX_EDIT_DEPENDENTS=on`.

`ix-test-output.sh` and `ix-stop.sh` use `ix hook` subcommands that are newer than the released Ix CLIs. Each asks `ix capabilities --format json` once per session; an ix without it, or without the hook, costs that one call and then nothing: no process, no output.

All hooks print nothing if `ix` is not in PATH or the backend is unreachable. The one-time "ix not found" notice is shown only with `IX_CLAUDE_HINTS=on`, and never from the async hooks (Claude Code hands an async hook's message to the model).

### Opt-in hooks

`ix-intercept.sh`, `ix-bash.sh` and `ix-pre-edit.sh` ship with the plugin but are not in `hooks/hooks.json`, so a default install starts no process on a Grep, Glob, Bash or Edit call. To use them, add them to your own Claude Code settings (`~/.claude/settings.json` or a project's `.claude/settings.json`) with the plugin's install path, and set their switch:

```json
{
  "hooks": {
    "PreToolUse": [
      { "matcher": "Grep|Glob", "hooks": [{ "type": "command", "command": "<plugin dir>/hooks/ix-intercept.sh", "timeout": 10 }] },
      { "matcher": "Bash", "hooks": [{ "type": "command", "command": "<plugin dir>/hooks/ix-bash.sh", "timeout": 10 }] },
      { "matcher": "Edit|Write|MultiEdit", "hooks": [{ "type": "command", "command": "<plugin dir>/hooks/ix-pre-edit.sh", "timeout": 10 }] }
    ]
  }
}
```

`<plugin dir>` is where Claude Code installed the plugin (`/plugin` shows it; usually under `~/.claude/plugins/`). Then `export IX_GREP_INTERCEPT=on` (for the first two) or `IX_PRE_EDIT_GATE=on` before starting Claude Code. These hooks add text next to the tool result; what they add stays in the conversation.

## Files the plugin writes

Outside its install directory, the hooks write only these. All are per user and safe to delete at any time; a hook recreates what it needs.

| Path | What | Bound | Switch |
|------|------|-------|--------|
| `~/.local/share/ix/plugin/ledger/ledger.jsonl` | One line per context injection; the `Stop` hook reads this session's lines to say how Ix helped on the turn | Past `IX_LEDGER_MAX_BYTES` (default 1 MiB) the oldest lines go, leaving about half | `IX_LEDGER_MODE=off` stops writing it |
| `~/.local/share/ix/plugin/errors/errors.jsonl` | One line per failed `ix` call, with secrets redacted; never sent anywhere | Past `IX_ERROR_MAX_BYTES` (default 1 MiB) the oldest lines go, leaving about half | `IX_ERROR_MODE=off` stops writing it |
| `${TMPDIR:-/tmp}/ix-plugin-cache-<uid>/` (private, `0700`) | Hook caches: health and Pro checks, briefing, once-per-session markers, map debounce stamps, the clock probe, the session's `ix capabilities` answer (`capabilities-<session>`) and Stop answer count (`stop-answers-<session>`) | Small files, one per project or session; not pruned, except those last two, dropped after a day | — |
| `${XDG_STATE_HOME:-~/.local/state}/ix-claude-plugin/` | The same caches except the clock probe, used only when the directory above is unusable (for example another user created it). When neither is usable, a hook run uses a fresh private `mktemp -d` directory in `$TMPDIR` and caches nothing | As above | — |
| `$IX_DEBUG_LOG` | Debug log, only when you set it (see below) | Not trimmed: unset it when done | Unset by default |

Hooks also create short-lived temp files in `$TMPDIR` for an `ix` command's stderr and remove them when it returns. `/ix-docs` writes the documentation you ask for into your project (`--out`).

## Debugging ix Hook Calls

If you want to see exactly which `ix` CLI commands Claude-triggered hooks run, start Claude Code with `IX_DEBUG_LOG` set in its environment:

```bash
export IX_DEBUG_LOG=/tmp/ix-hooks.log
tail -f /tmp/ix-hooks.log
```

The hooks will append lines like:

```text
[2026-04-19T12:34:56-0700] [ix-intercept] CMD ix locate AuthService --format json
[2026-04-19T12:34:56-0700] [ix-intercept] CMD ix callers AuthService --format json
```

`CMD ...` lines are the exact shell-escaped `ix` invocations. `INJECT ...` lines show the exact context a hook injected back into Claude.

Every hook run also ends with exactly one `EXIT` line, on every path (including the runs where the hook decided to say nothing): wall time in milliseconds from the hook's first line to its exit, its exit code, and the payload's `tool_name` (`-` when there is none):

```text
[2026-10-15T18:54:03] [ix-intercept] EXIT ms=37 rc=0 tool=Grep
```

To see where a recorded session's hook time went, sum them by hook:

```bash
awk '/ EXIT ms=/ { sub(/^ms=/, "", $4); n[$2]++; t[$2] += $4 }
     END { for (h in t) printf "%-16s %5d runs %8d ms\n", h, n[h], t[h] }' /tmp/ix-hooks.log
```

With `IX_DEBUG_LOG` unset the hooks skip all of this: no timer, no trap, no file.

## Uninstall

```
/plugin uninstall ix-memory
```
