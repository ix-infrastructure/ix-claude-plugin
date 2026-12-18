#!/usr/bin/env bash
# Copyright 2026 Ix Infrastructure Inc.

# ix-stop.sh — Stop hook: call sites an edit may have left behind (opt-in)
#
# Hands the hook input to `ix hook claude-stop`. Before Claude finishes, Ix
# re-checks every file in the working tree's diff and, when it is confident
# that call sites still use the old form of a symbol Claude changed (a removed
# or renamed definition, a changed signature or type), lists them, capped at
# about 300 tokens. With IX_STOP_MODE=block it answers {"decision":"block",
# "reason":...}, which keeps Claude going for one more turn with that list; with
# IX_STOP_MODE=context it answers Stop additionalContext instead. Either way
# the answer is passed on unchanged; when nothing confident is left, nothing.
#
# Off by default (CLAUDE.md, "Output contract", rule 4: an appended fact needs
# an opt-in switch). IX_STOP_MODE is Ix's own switch: unset or `off` here
# means off, and the hook exits before reading stdin. `block` or `context`
# turns it on and reaches `ix hook` unchanged.
#
# Limits on top of Ix's own (it raises one unresolved set once, and blocks at
# most twice per session):
#   - never while Claude is already continuing from a Stop hook
#     (stop_hook_active), so it can never block twice in a row;
#   - at most 2 answers per session, counted here, after which ix is not run;
#   - an answer over 2400 characters is dropped.
# Silent with an ix without the hook (checked once per session with
# `ix capabilities`, lib/capabilities.sh), no ix, a failure or a timeout
# (IX_STOP_TIMEOUT, 8s).
#
# Exit 0 + JSON stdout → decision block (or Stop additionalContext)
# Exit 0 + no stdout  → no-op

# One EXIT line with this run's wall time in IX_DEBUG_LOG; nothing when unset.
[ -z "${IX_DEBUG_LOG:-}" ] || source "${BASH_SOURCE[0]%/*}/lib/timing.sh" ix-stop 2>/dev/null

set -euo pipefail

# Off: exit before reading stdin, jq or the library.
case "${IX_STOP_MODE:-off}" in
  block|context) ;;
  *) exit 0 ;;
esac

INPUT=""
IFS= read -r -d '' INPUT || true
# Claude is already taking the extra turn a Stop hook asked for.
_re='"stop_hook_active"[[:space:]]*:[[:space:]]*true'
if [[ "${INPUT}" =~ ${_re} ]]; then exit 0; fi

_HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${_HOOK_DIR}/lib/capabilities.sh"
_cap=0
ix_caps_cached claude-stop "${INPUT}" || _cap=$?
[ "${_cap}" -ne 1 ] || exit 0

# ── Shared library ────────────────────────────────────────────────────────────
source "${_HOOK_DIR}/lib/index.sh"
IX_HOOK_NAME="ix-stop"
ix_health_check

_IX_STOP_MAX_ANSWERS=2
_IX_STOP_MAX_CHARS=2400
_count_file="${IX_STATE_DIR}/stop-answers-${_IX_CAPS_SID:-none}"
_count=0
if [ -f "${_count_file}" ] && [ ! -L "${_count_file}" ]; then
  IFS= read -r _count < "${_count_file}" 2>/dev/null || true
  [[ "${_count}" =~ ^[0-9]+$ ]] || _count=0
fi
if [ "${_count}" -ge "${_IX_STOP_MAX_ANSWERS}" ]; then
  ix_log "SKIP ${_count} Stop answers this session already (cap ${_IX_STOP_MAX_ANSWERS})"
  exit 0
fi

# Under the 10s hooks.json timeout, whatever the probe took.
ix_budget_start 8
if [ "${_cap}" -eq 2 ] && ! ix_caps_probe claude-stop; then
  ix_log "SKIP this ix has no \`ix hook claude-stop\`"
  exit 0
fi

_t0=$(ix_now_ms)
ix_log_command ix hook claude-stop
_out=""
_status=0
_out=$(printf '%s' "${INPUT}" | ix_run_bounded "${IX_STOP_TIMEOUT:-8}" ix hook claude-stop 2>/dev/null) \
  || _status=$?
if [ "${_status}" -ne 0 ] || [ -z "${_out}" ]; then
  ix_log "SKIP ix hook claude-stop: exit ${_status}, ${#_out} chars (nothing unresolved, or nothing to say)"
  exit 0
fi

# Only the answer the chosen mode asks for, and only the keys Claude Code reads.
_reply=$(printf '%s' "${_out}" | jq -c --arg mode "${IX_STOP_MODE}" --argjson max "${_IX_STOP_MAX_CHARS}" '
  def text_ok: type == "string" and length > 0 and length <= $max;
  if type != "object" then empty
  elif $mode == "block" and .decision == "block" and (.reason | text_ok)
    then {decision: "block", reason: .reason}
  elif $mode == "context" and (.hookSpecificOutput | type) == "object"
       and .hookSpecificOutput.hookEventName == "Stop"
       and (.hookSpecificOutput.additionalContext | text_ok)
    then {hookSpecificOutput: {hookEventName: "Stop",
                               additionalContext: .hookSpecificOutput.additionalContext}}
  else empty end' 2>/dev/null || true)
if [ -z "${_reply}" ]; then
  ix_log "SKIP ix hook claude-stop printed no usable ${IX_STOP_MODE} answer (${#_out} chars)"
  exit 0
fi

{ [ ! -L "${_count_file}" ] && printf '%s\n' "$(( _count + 1 ))" > "${_count_file}"; } 2>/dev/null || true
find "${IX_STATE_DIR}" -maxdepth 1 -type f -name 'stop-answers-*' -mmin +1440 -delete 2>/dev/null || true

ix_log "DECISION ${IX_STOP_MODE} $(( _count + 1 ))/${_IX_STOP_MAX_ANSWERS} ($(( $(ix_now_ms) - _t0 ))ms)"
ix_log_injection "${IX_STOP_MODE}" "${_reply}"
printf '%s\n' "${_reply}"
exit 0
