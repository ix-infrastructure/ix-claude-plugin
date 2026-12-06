#!/usr/bin/env bash
# Copyright 2026 Ix Infrastructure Inc.

# tests/prefix_budget.sh — static guard for the plugin's fixed prompt cost.
#
# Usage: bash tests/prefix_budget.sh
# Requires: bash, jq, awk, grep
# Exit code: 0 if every check passes, 1 otherwise.
#
# "Prefix" is text that is in the model's input whether or not Ix has anything
# to say: agent and skill listings, MCP tool definitions, SessionStart text,
# per-prompt instructions. The plugin's budget for it is zero (CLAUDE.md,
# "Output contract"). This script fails when a change would add any:
#   - a file under agents/ (every agent's description is listed in every call);
#   - a skill without `disable-model-invocation: true` (its description would
#     be listed in every call);
#   - an MCP server (.mcp.json, or mcpServers in a manifest);
#   - a SessionStart hook;
#   - a default-on per-prompt instruction or Pro briefing;
#   - the opt-in PreToolUse hooks registered by default;
#   - an async hook that can print the "ix not found" notice;
#   - a skill or brief that still hands work to the removed ix-explorer agent.
# The runtime side (every registered hook prints nothing by default) is in
# tests/test_hooks.sh, section "zero prefix by default".

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}" || exit 1

PASS=0
FAIL=0
ok()  { printf '  [ok] %s\n' "$1"; PASS=$(( PASS + 1 )); }
bad() { printf '  [FAIL] %s\n' "$1"; FAIL=$(( FAIL + 1 )); }

echo "── prefix budget ──"

# 1. No agents.
if [ -d agents ] && [ -n "$(find agents -type f 2>/dev/null)" ]; then
  bad "agents/ holds files (each agent description is listed in every model call): $(find agents -type f | tr '\n' ' ')"
else
  ok "no agents"
fi
if jq -e 'has("agents")' .claude-plugin/plugin.json >/dev/null 2>&1; then
  bad "plugin.json declares agents"
else
  ok "plugin.json declares no agents"
fi

# 2. Every skill hidden from the model.
_n=0
for f in skills/*/SKILL.md; do
  [ -e "$f" ] || continue
  _n=$(( _n + 1 ))
  if awk 'NR==1{if($0!="---")exit; next} /^---[[:space:]]*$/{exit} /^disable-model-invocation:[[:space:]]*true[[:space:]]*$/{found=1} END{exit !found}' "$f"; then
    ok "$f hidden from the model"
  else
    bad "$f: frontmatter lacks disable-model-invocation: true"
  fi
done
[ "${_n}" -gt 0 ] || bad "no skills/*/SKILL.md found (wrong directory?)"

# 3. No MCP server.
if [ -e .mcp.json ]; then
  bad ".mcp.json exists (its tools would be listed in every model call)"
else
  ok "no .mcp.json"
fi
for m in .claude-plugin/plugin.json .claude-plugin/marketplace.json; do
  if jq -e '[.. | objects | has("mcpServers")] | any' "$m" >/dev/null 2>&1; then
    bad "$m declares mcpServers"
  else
    ok "$m declares no mcpServers"
  fi
done

# 4. No SessionStart hook; the opt-in PreToolUse hooks are not registered.
if jq -e '.hooks | has("SessionStart")' hooks/hooks.json >/dev/null 2>&1; then
  bad "hooks/hooks.json registers a SessionStart hook"
else
  ok "no SessionStart hook"
fi
_registered=$(jq -r '.. | .command? // empty' hooks/hooks.json | sed 's|.*/||' | sort -u)
for h in ix-intercept.sh ix-bash.sh ix-pre-edit.sh; do
  if printf '%s\n' "${_registered}" | grep -qxF "$h"; then
    bad "hooks/hooks.json registers opt-in hook $h (register it by hand instead)"
  else
    ok "$h not registered by default"
  fi
done

# 5. Per-prompt text off by default: the attribution instruction and the Pro
#    briefing are opt-in.
if grep -q 'IX_ANNOTATE_MODE:-off' hooks/ix-briefing.sh \
    && ! grep -q 'IX_ANNOTATE_MODE:-brief' hooks/ix-briefing.sh hooks/ix-annotate.sh hooks/lib/index.sh; then
  ok "attribution instruction off by default (IX_ANNOTATE_MODE)"
else
  bad "IX_ANNOTATE_MODE must default to off in hooks/ix-briefing.sh, hooks/ix-annotate.sh and hooks/lib/index.sh"
fi
if grep -q 'IX_CLAUDE_HINTS:-off' hooks/ix-briefing.sh; then
  ok "Pro briefing behind IX_CLAUDE_HINTS (off by default)"
else
  bad "hooks/ix-briefing.sh must keep the Pro briefing behind IX_CLAUDE_HINTS (default off)"
fi

# 6. Async hooks never print: each async hook marks itself before the health
#    check, so the "ix not found" notice is never handed to the model.
for h in $(jq -r '.. | objects | select(.async == true) | .command' hooks/hooks.json | sed 's|.*/||'); do
  if grep -q '^IX_HOOK_ASYNC=1' "hooks/$h"; then
    ok "async $h sets IX_HOOK_ASYNC"
  else
    bad "async $h does not set IX_HOOK_ASYNC=1 before ix_health_check"
  fi
done

# 7. Skills hand deep work to a general-purpose subagent, not to a plugin agent.
_named=$(grep -rln 'ix-explorer' skills/ 2>/dev/null || true)
if [ -n "${_named}" ]; then
  bad "skills still name ix-explorer: $(printf '%s' "${_named}" | tr '\n' ' ')"
else
  ok "no skill or brief names ix-explorer"
fi
for f in skills/ix-understand/SKILL.md skills/ix-docs/SKILL.md skills/ix-debug/SKILL.md \
         skills/ix-plan/SKILL.md skills/ix-architecture/SKILL.md; do
  if grep -q 'subagent_type: "general-purpose"' "$f"; then
    ok "$f delegates to a general-purpose subagent"
  else
    bad "$f: no general-purpose hand-off"
  fi
done
for f in skills/*/*-brief.md; do
  [ -e "$f" ] || continue
  if grep -q 'explorer-rules.md' "$f"; then
    ok "$f points to explorer-rules.md"
  else
    bad "$f does not point to explorer-rules.md"
  fi
done
[ -f skills/explorer-rules.md ] && ok "skills/explorer-rules.md exists" || bad "skills/explorer-rules.md missing"

echo ""
echo "prefix budget: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" -eq 0 ]
