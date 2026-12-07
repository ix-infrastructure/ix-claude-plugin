#!/usr/bin/env bash
# Copyright 2026 Ix Infrastructure Inc.

# ix-test-output.sh — PostToolUse hook for Bash: long test output, compacted
#
# Hands the hook input to `ix hook claude-test-output`. When the command was a
# test run and its output is long, Ix answers with a shorter version (the
# failing tests, their messages, the project's own stack frames, the summary
# lines and the path of the saved full log) as
# hookSpecificOutput.updatedToolOutput: the model reads that in place of the
# original output. Nothing is added to the result; it is replaced, and only by
# something no longer than the original (CLAUDE.md, "Output contract", rule 3).
#
# Silent in every other case: not a test run, short output, an ix without the
# hook (checked once per session with `ix capabilities`, lib/capabilities.sh),
# no ix, a failure or timeout, or an answer that is not a shorter replacement.
#
# Cost per Bash call: output no longer than IX_TEST_OUTPUT_MIN_CHARS (Ix's own
# threshold, default 4000) is judged from the input's length and never reaches
# ix. An ix without the hook costs one `ix capabilities` per session, then no
# process at all.
#
# On by default: it only replaces output, never adds to it.
# IX_TEST_OUTPUT=off (Ix's own switch) turns it off before stdin is read.
# IX_TEST_OUTPUT_TIMEOUT (8s) bounds the ix call.
#
# Exit 0 + JSON stdout → hookSpecificOutput.updatedToolOutput replaces the output
# Exit 0 + no stdout  → no-op

# One EXIT line with this run's wall time in IX_DEBUG_LOG; nothing when unset.
[ -z "${IX_DEBUG_LOG:-}" ] || source "${BASH_SOURCE[0]%/*}/lib/timing.sh" ix-test-output 2>/dev/null

set -euo pipefail

# Off: exit before reading stdin, jq or the library.
[ "${IX_TEST_OUTPUT:-on}" != "off" ] || exit 0

INPUT=""
IFS= read -r -d '' INPUT || true

# Ix leaves output of at most IX_TEST_OUTPUT_MIN_CHARS alone. The input JSON
# holds the output plus more, escaped, so an input that short cannot hold
# output Ix would compact.
_min="${IX_TEST_OUTPUT_MIN_CHARS:-4000}"
[[ "${_min}" =~ ^[0-9]+$ ]] || _min=4000
[ "${#INPUT}" -gt "${_min}" ] || exit 0

_HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${_HOOK_DIR}/lib/capabilities.sh"
_cap=0
ix_caps_cached claude-test-output "${INPUT}" || _cap=$?
[ "${_cap}" -ne 1 ] || exit 0

# ── Shared library ────────────────────────────────────────────────────────────
source "${_HOOK_DIR}/lib/index.sh"
IX_HOOK_NAME="ix-test-output"
ix_health_check
# Under the 10s hooks.json timeout, whatever the probe took.
ix_budget_start 8
if [ "${_cap}" -eq 2 ] && ! ix_caps_probe claude-test-output; then
  ix_log "SKIP this ix has no \`ix hook claude-test-output\`"
  exit 0
fi

_t0=$(ix_now_ms)
ix_log_command ix hook claude-test-output
_out=""
_status=0
_out=$(printf '%s' "${INPUT}" | ix_run_bounded "${IX_TEST_OUTPUT_TIMEOUT:-8}" ix hook claude-test-output 2>/dev/null) \
  || _status=$?
if [ "${_status}" -ne 0 ] || [ -z "${_out}" ]; then
  ix_log "SKIP ix hook claude-test-output: exit ${_status}, ${#_out} chars (not a long test run, or nothing to say)"
  exit 0
fi

# Pass Ix's answer on only if it is a PostToolUse replacement no longer than
# the output it replaces (stdout and stderr, as Ix joins them).
_reply=$(printf '%s\n%s\n' "${INPUT}" "${_out}" | jq -cs '
  (.[0].tool_response // {}) as $r
  | ($r.stdout | if type == "string" then . else "" end) as $o
  | ($r.stderr | if type == "string" then . else "" end) as $e
  | (if $o != "" and $e != "" then ($o | length) + 1 + ($e | length)
     else ($o | length) + ($e | length) end) as $orig
  | .[1] as $x
  | if ($x | type) == "object"
       and ($x.hookSpecificOutput | type) == "object"
       and $x.hookSpecificOutput.hookEventName == "PostToolUse"
       and ($x.hookSpecificOutput.updatedToolOutput | type) == "object"
       and ($x.hookSpecificOutput.updatedToolOutput.stdout | type) == "string"
    then $x.hookSpecificOutput.updatedToolOutput as $u
      | (($u.stdout | length)
         + ($u.stderr | if type == "string" then length else 0 end)) as $new
      | if $new <= $orig
        then {hookSpecificOutput: {hookEventName: "PostToolUse", updatedToolOutput: $u}}
        else empty end
    else empty end' 2>/dev/null || true)
if [ -z "${_reply}" ]; then
  ix_log "SKIP ix hook claude-test-output printed no shorter replacement (${#_out} chars)"
  exit 0
fi

ix_log "DECISION replace test output ($(( $(ix_now_ms) - _t0 ))ms)"
printf '%s\n' "${_reply}"
exit 0
