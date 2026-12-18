#!/usr/bin/env bash
# Copyright 2026 Ix Infrastructure Inc.

# tests/test_hooks.sh — Integration test harness for ix Claude plugin hooks.
#
# Usage: bash tests/test_hooks.sh
# Requires: bash, jq
# Exit code: 0 if all tests pass, 1 if any fail.

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$(cd "${TESTS_DIR}/../hooks" && pwd)"
FX_IN="${TESTS_DIR}/fixtures/hook_inputs"
FX_IX="${TESTS_DIR}/fixtures/ix_outputs"

PASS_COUNT=0
FAIL_COUNT=0
TEST_TMPDIR=$(mktemp -d)
trap 'rm -rf "${TEST_TMPDIR}"' EXIT

# The search hints (ix-bash.sh, ix-intercept.sh), the pre-edit warning, the
# post-edit dependents, the Pro session briefing (IX_CLAUDE_HINTS) and the
# attribution instruction / summary (IX_ANNOTATE_MODE) are off by default. Every
# case below runs them switched on, where they must behave as they did when they
# were on by default; the "off by default" and "zero prefix" sections turn the
# switches back off (_switches_default).
_switches_on() {
  export IX_GREP_INTERCEPT=on IX_EDIT_DEPENDENTS=on IX_PRE_EDIT_GATE=on
  export IX_CLAUDE_HINTS=on IX_ANNOTATE_MODE=brief
  unset IX_BASH_EDIT_CLASSIFIER
}
_switches_default() {
  unset IX_GREP_INTERCEPT IX_EDIT_DEPENDENTS IX_PRE_EDIT_GATE IX_BASH_EDIT_CLASSIFIER
  unset IX_CLAUDE_HINTS IX_ANNOTATE_MODE IX_ANNOTATE_CHANNEL IX_ISSUE_START
  unset IX_STOP_MODE IX_TEST_OUTPUT IX_TEST_OUTPUT_MIN_CHARS
}
_switches_on

# ── Output helpers ─────────────────────────────────────────────────────────────

pass() { printf 'PASS  %s\n' "$1"; PASS_COUNT=$(( PASS_COUNT + 1 )); }
fail() { printf 'FAIL  %s — %s\n' "$1" "$2"; FAIL_COUNT=$(( FAIL_COUNT + 1 )); }
section() { printf '\n── %s ─────────────────────────────────────────────────\n' "$1"; }

# ── Claude Code hook output schema ───────────────────────────────────────────
# What Claude Code 2.1.287 accepts on a command hook's stdout, from the zod
# hook-output schemas in its binary and https://code.claude.com/docs/en/hooks:
#   top level: continue, suppressOutput, stopReason, decision (approve|block),
#              reason, systemMessage, terminalSequence, hookSpecificOutput
#   hookSpecificOutput: hookEventName must equal the firing event, plus that
#              event's own keys (PreToolUse: permissionDecision
#              allow|deny|ask|defer, permissionDecisionReason, updatedInput,
#              additionalContext; UserPromptSubmit/Stop/PostToolUse:
#              additionalContext; ...)
# Anything else is dropped with "Hook JSON output had unrecognized keys
# (ignored)" -- which is what happened to every top-level additionalContext
# this plugin printed. Two plugin rules are checked alongside (prefix
# "policy:"): never emit permissionDecision "allow" (it skips the user's
# permission prompt), and never give a Stop hook additionalContext (it makes
# the model take another turn) unless the person asked for exactly that:
# ix-stop.sh with IX_STOP_MODE=context, checked in check_host_schema.

# hook_event_for <hook.sh> — the event hooks/hooks.json registers it under.
hook_event_for() {
  case "$1" in
    ix-briefing.sh) echo "UserPromptSubmit" ;;
    ix-intercept.sh|ix-bash.sh|ix-pre-edit.sh) echo "PreToolUse" ;;
    ix-ingest.sh|ix-dependents.sh|ix-test-output.sh) echo "PostToolUse" ;;
    ix-annotate.sh|ix-map.sh|ix-stop.sh) echo "Stop" ;;
    *) echo "" ;;
  esac
}

# host_schema_violations <event> <stdout> — prints one line per violation.
host_schema_violations() {
  local _event="$1" _json="$2"
  [ -n "${_json}" ] || return 0
  printf '%s' "${_json}" | jq -rs --arg ev "${_event}" '
    def top_keys: ["continue","suppressOutput","stopReason","decision","reason",
                   "systemMessage","terminalSequence","hookSpecificOutput"];
    def hso_keys: {
      "PreToolUse": ["hookEventName","permissionDecision","permissionDecisionReason",
                     "updatedInput","additionalContext"],
      "PostToolUse": ["hookEventName","additionalContext","classifierContext",
                      "updatedToolOutput","updatedMCPToolOutput"],
      "UserPromptSubmit": ["hookEventName","additionalContext","sessionTitle",
                           "suppressOriginalPrompt"],
      "Stop": ["hookEventName","additionalContext"]
    };
    if length != 1 then "stdout is \(length) JSON values, not one object"
    elif (.[0] | type) != "object" then "stdout is a JSON \(.[0] | type), not an object"
    else .[0] |
      ( (keys - top_keys)[] | "unrecognized top-level key: \(.)" ),
      ( select(has("decision") and ((.decision == "approve" or .decision == "block") | not))
        | "decision must be approve|block, got: \(.decision)" ),
      ( select(has("hookSpecificOutput")) | .hookSpecificOutput as $h
        | if ($h | type) != "object" then "hookSpecificOutput is not an object"
          else
            ( select($h.hookEventName != $ev)
              | "hookSpecificOutput.hookEventName \($h.hookEventName) != firing event \($ev)" ),
            ( (($h | keys) - (hso_keys[$ev] // ["hookEventName"]))[]
              | "unrecognized key for \($ev): hookSpecificOutput.\(.)" ),
            ( select($h | has("permissionDecision"))
              | if (["allow","deny","ask","defer"] | index($h.permissionDecision)) == null
                then "permissionDecision must be allow|deny|ask|defer, got: \($h.permissionDecision)"
                elif $h.permissionDecision == "allow"
                then "policy: permissionDecision allow skips the user permission prompt"
                else empty end ),
            ( select($h | has("additionalContext"))
              | if ($h.additionalContext | type) != "string" then "additionalContext is not a string"
                elif $ev == "Stop" then "policy: Stop additionalContext makes the model take another turn"
                else empty end )
          end )
    end' 2>/dev/null || echo "stdout is not valid JSON: ${_json:0:80}"
}

# check_host_schema <label> — fail if the last hook output (_OUT, event
# _HOOK_EVENT) is not something Claude Code reads. Silent when it is, so it can
# ride along on every run_hook without inflating the pass count.
check_host_schema() {
  local _label="$1" _v
  [ -n "${_OUT:-}" ] && [ -n "${_HOOK_EVENT:-}" ] || return 0
  _v=$(host_schema_violations "${_HOOK_EVENT}" "${_OUT}")
  case "${_label}" in
    ix-stop.sh*IX_STOP_MODE=context*)
      _v=$(printf '%s\n' "${_v}" | grep -v '^policy: Stop additionalContext' || true) ;;
  esac
  [ -z "${_v}" ] || fail "schema/${_label}" "$(printf '%s' "${_v}" | tr '\n' ';')"
}

# ── Hook runner ───────────────────────────────────────────────────────────────
# run_hook <hook.sh> <fixture_path> [KEY=VAL ...]
# Sets globals _OUT (stdout) and _RC (exit code).
# Extra KEY=VAL pairs are passed to env before the hook, after defaults.
run_hook() {
  local _hook="${HOOKS_DIR}/$1" _input="$2"; shift 2
  local _run_tmp; _run_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
  _HOOK_EVENT=$(hook_event_for "$(basename "${_hook}")")
  _RC=0
  # IX_LEDGER_MODE=off: skip async ledger writes (not relevant to hook output)
  # IX_ERROR_MODE=off: suppress error-log writes during tests
  # TMPDIR per-run: prevents cache bleed between test cases
  _OUT=$(env \
    TMPDIR="${_run_tmp}" \
    IX_HEALTH_CACHE="${_run_tmp}/ix-healthy" \
    IX_MAP_DEBOUNCE_FILE="${_run_tmp}/ix-map-last" \
    IX_MAP_LOCK_PATH="${_run_tmp}/ix-map.lock" \
    IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="off" \
    "$@" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${_hook}" < "${_input}" 2>/dev/null) || _RC=$?
  check_host_schema "$(basename "${_hook}") < $(basename "${_input}")${*:+ $*}"
}

run_hook_with_debug_log() {
  local _hook="${HOOKS_DIR}/$1" _input="$2"; shift 2
  local _run_tmp; _run_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
  _HOOK_EVENT=$(hook_event_for "$(basename "${_hook}")")
  _IX_DEBUG_LOG="${_run_tmp}/ix-hooks.log"
  _RC=0
  _OUT=$(env \
    TMPDIR="${_run_tmp}" \
    IX_HEALTH_CACHE="${_run_tmp}/ix-healthy" \
    IX_MAP_DEBOUNCE_FILE="${_run_tmp}/ix-map-last" \
    IX_MAP_LOCK_PATH="${_run_tmp}/ix-map.lock" \
    IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="off" \
    IX_DEBUG_LOG="${_IX_DEBUG_LOG}" \
    "$@" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${_hook}" < "${_input}" 2>/dev/null) || _RC=$?
  check_host_schema "$(basename "${_hook}") < $(basename "${_input}")${*:+ $*}"
}

# run_hook_with_error_ledger <hook.sh> <fixture_path> [KEY=VAL ...]
# run_hook_with_debug_log with the error ledger (ix-errors.sh) switched on in a
# throwaway HOME. Sets _IX_ERROR_LEDGER to its errors.jsonl.
# ix_capture_async writes from a disowned background subshell, so `9>&1` hands
# that subshell the end of the $(...) pipe: the substitution returns only once
# every process the hook started has exited, and the ledger is complete when
# this returns -- no sleep, no race.
run_hook_with_error_ledger() {
  local _hook="${HOOKS_DIR}/$1" _input="$2"; shift 2
  local _run_tmp; _run_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
  mkdir -p "${_run_tmp}/home"
  _HOOK_EVENT=$(hook_event_for "$(basename "${_hook}")")
  _IX_DEBUG_LOG="${_run_tmp}/ix-hooks.log"
  _IX_ERROR_LEDGER="${_run_tmp}/home/.local/share/ix/plugin/errors/errors.jsonl"
  _RC=0
  _OUT=$(env \
    HOME="${_run_tmp}/home" \
    TMPDIR="${_run_tmp}" \
    IX_HEALTH_CACHE="${_run_tmp}/ix-healthy" \
    IX_MAP_DEBOUNCE_FILE="${_run_tmp}/ix-map-last" \
    IX_MAP_LOCK_PATH="${_run_tmp}/ix-map.lock" \
    IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="local" \
    IX_DEBUG_LOG="${_IX_DEBUG_LOG}" \
    "$@" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${_hook}" < "${_input}" 2>/dev/null 9>&1) || _RC=$?
  check_host_schema "$(basename "${_hook}") < $(basename "${_input}")${*:+ $*}"
}

# error_ledger_entries — the last run's error-ledger entries, one per line,
# without the timestamp and with exit_code as "N", sorted: what a run filed,
# comparable across exit codes.
error_ledger_entries() {
  [ -f "${_IX_ERROR_LEDGER:-}" ] || return 0
  jq -c 'del(.ts) | .exit_code = "N"' "${_IX_ERROR_LEDGER}" 2>/dev/null | sort
}

# assert_like_exit_1 <label> <hook.sh> <input> "<EXIT vars>" <entries> <miss> [KEY=VAL ...]
#
# Ix #853 splits what used to be exit 1 for a graph lookup: 2 ambiguous target,
# 3 not found, 4 workspace not mapped, each still printing its record on stdout.
# Runs the hook with every named IX_MOCK_*_EXIT at 1, then at 2, 3 and 4, with
# the same bodies (KEY=VAL). Each run must exit as exit 1 did, print exactly
# what it printed, and file the same error-ledger entries -- <entries> of them,
# so a ledger that stays empty is asserted to be empty, not merely unchanged.
# With a <miss> prefix ("MISS ix locate exited"), the debug log must also say
# "<miss> <code> with a body".
assert_like_exit_1() {
  local _label="$1" _hook="$2" _input="$3" _vars="$4" _want="$5" _miss="$6"; shift 6
  local _code _v _env _base_out="" _base_rc=0 _base_ledger="" _ledger _n
  for _code in 1 2 3 4; do
    _env=()
    for _v in ${_vars}; do _env+=("${_v}=${_code}"); done
    run_hook_with_error_ledger "${_hook}" "${_input}" "$@" "${_env[@]}"
    _ledger=$(error_ledger_entries)
    _n=0; [ -z "${_ledger}" ] || _n=$(printf '%s\n' "${_ledger}" | wc -l | tr -d ' ')
    if [ "${_code}" -eq 1 ]; then
      _base_out="${_OUT}"; _base_rc="${_RC}"; _base_ledger="${_ledger}"
      if [ "${_n}" -eq "${_want}" ]; then
        pass "${_label} (exit 1): files ${_want} ix error(s)"
      else
        fail "${_label} (exit 1): files ${_want} ix error(s)" "got ${_n}: ${_ledger:0:200}"
      fi
    else
      if [ "${_RC}" -eq "${_base_rc}" ] && [ "${_OUT}" = "${_base_out}" ]; then
        pass "${_label} (exit ${_code}): same outcome as exit 1"
      else
        fail "${_label} (exit ${_code}): same outcome as exit 1" \
          "rc ${_RC} vs ${_base_rc}; got: ${_OUT:0:120} — exit 1 gave: ${_base_out:0:120}"
      fi
      if [ "${_ledger}" = "${_base_ledger}" ] && [ "${_n}" -eq "${_want}" ]; then
        pass "${_label} (exit ${_code}): error ledger as for exit 1"
      else
        fail "${_label} (exit ${_code}): error ledger as for exit 1" \
          "got ${_n}: ${_ledger:0:200} — exit 1 filed: ${_base_ledger:0:200}"
      fi
    fi
    if [ -n "${_miss}" ]; then
      assert_log_contains "${_label} (exit ${_code}): logged as a miss" "${_miss} ${_code} with a body"
    fi
  done
}

# ── Assert helpers ────────────────────────────────────────────────────────────

# Assert exit 0 and no stdout.
assert_empty() {
  local _name="$1"
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"; return
  fi
  if [ -n "${_OUT}" ]; then
    fail "${_name}" "expected no output, got: ${_OUT:0:100}"; return
  fi
  pass "${_name}"
}

# Assert exit 0, valid JSON whose hookSpecificOutput.additionalContext (the
# only place Claude Code reads hook context from) contains a given prefix, with
# hookEventName = _HOOK_EVENT and no permission decision. Also enforces the
# 10 000-char injection cap.
assert_additional_context() {
  local _name="$1" _prefix="${2:-[ix}"
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"; return
  fi
  if [ -z "${_OUT}" ]; then
    fail "${_name}" "expected JSON output, got nothing"; return
  fi
  if ! echo "${_OUT}" | jq -e . >/dev/null 2>&1; then
    fail "${_name}" "invalid JSON: ${_OUT:0:100}"; return
  fi
  local _ctx _ev _v
  if echo "${_OUT}" | jq -e 'has("additionalContext")' >/dev/null 2>&1; then
    fail "${_name}" "top-level additionalContext (ignored by Claude Code) — output: ${_OUT:0:100}"; return
  fi
  _ctx=$(echo "${_OUT}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true)
  if [ -z "${_ctx}" ]; then
    fail "${_name}" "missing hookSpecificOutput.additionalContext — output: ${_OUT:0:100}"; return
  fi
  _ev=$(echo "${_OUT}" | jq -r '.hookSpecificOutput.hookEventName // empty' 2>/dev/null || true)
  if [ "${_ev}" != "${_HOOK_EVENT:-}" ]; then
    fail "${_name}" "hookEventName '${_ev}', expected '${_HOOK_EVENT:-<unset>}'"; return
  fi
  if echo "${_OUT}" | jq -e '.hookSpecificOutput | has("permissionDecision")' >/dev/null 2>&1; then
    fail "${_name}" "context-only output carries a permissionDecision — output: ${_OUT:0:140}"; return
  fi
  _v=$(host_schema_violations "${_HOOK_EVENT:-}" "${_OUT}")
  if [ -n "${_v}" ]; then
    fail "${_name}" "schema: ${_v}"; return
  fi
  if [[ "${_ctx}" != *"${_prefix}"* ]]; then
    fail "${_name}" "additionalContext missing '${_prefix}' — got: ${_ctx:0:100}"; return
  fi
  if [ "${#_OUT}" -gt 10000 ]; then
    fail "${_name}" "output exceeds 10000-char injection cap: ${#_OUT} chars"; return
  fi
  pass "${_name}"
}

assert_block_decision() {
  local _name="$1" _needle="${2:-}"
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"; return
  fi
  if [ -z "${_OUT}" ]; then
    fail "${_name}" "expected JSON output, got nothing"; return
  fi
  if ! echo "${_OUT}" | jq -e '.decision == "block" and (.reason | type == "string")' >/dev/null 2>&1; then
    fail "${_name}" "expected block decision JSON — output: ${_OUT:0:140}"; return
  fi
  local _reason
  _reason=$(echo "${_OUT}" | jq -r '.reason // empty' 2>/dev/null || true)
  if [ -n "${_needle}" ] && [[ "${_reason}" != *"${_needle}"* ]]; then
    fail "${_name}" "reason missing '${_needle}' — got: ${_reason:0:180}"; return
  fi
  pass "${_name}"
}

# Assert exit 0, valid JSON with hookSpecificOutput.additionalContext and NO
# permissionDecision. structured mode used to send "allow", which made Claude
# Code skip the user's permission prompt for the tool call (every Bash command
# containing grep, every Edit/Write the hook warned about).
assert_structured() {
  local _name="$1"
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"; return
  fi
  if [ -z "${_OUT}" ]; then
    fail "${_name}" "expected JSON output, got nothing"; return
  fi
  if ! echo "${_OUT}" | jq -e '.hookSpecificOutput' >/dev/null 2>&1; then
    fail "${_name}" "missing hookSpecificOutput — output: ${_OUT:0:100}"; return
  fi
  local _ctx _decision
  _ctx=$(echo "${_OUT}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true)
  _decision=$(echo "${_OUT}" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null || true)
  if [ -z "${_ctx}" ]; then
    fail "${_name}" "missing hookSpecificOutput.additionalContext"; return
  fi
  if [ -n "${_decision}" ]; then
    fail "${_name}" "expected no permissionDecision, got: ${_decision}"; return
  fi
  pass "${_name}"
}

# Assert exit 0, valid JSON with systemMessage containing a given substring.
assert_system_message() {
  local _name="$1" _needle="$2"
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"; return
  fi
  if [ -z "${_OUT}" ]; then
    fail "${_name}" "expected JSON output, got nothing"; return
  fi
  if ! echo "${_OUT}" | jq -e '.systemMessage' >/dev/null 2>&1; then
    fail "${_name}" "missing systemMessage — output: ${_OUT:0:100}"; return
  fi
  local _msg
  _msg=$(echo "${_OUT}" | jq -r '.systemMessage // empty' 2>/dev/null || true)
  if [[ "${_msg}" != *"${_needle}"* ]]; then
    fail "${_name}" "systemMessage missing '${_needle}' — got: ${_msg:0:140}"; return
  fi
  pass "${_name}"
}

assert_no_hook_specific_output() {
  local _name="$1"
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"; return
  fi
  if [ -z "${_OUT}" ]; then
    fail "${_name}" "expected JSON output, got nothing"; return
  fi
  if echo "${_OUT}" | jq -e '.hookSpecificOutput' >/dev/null 2>&1; then
    fail "${_name}" "unexpected hookSpecificOutput present — output: ${_OUT:0:120}"; return
  fi
  pass "${_name}"
}

assert_log_contains() {
  local _name="$1" _needle="$2"
  if [ ! -f "${_IX_DEBUG_LOG:-}" ]; then
    fail "${_name}" "debug log missing at ${_IX_DEBUG_LOG:-<unset>}"; return
  fi
  if ! grep -Fq -- "$_needle" "${_IX_DEBUG_LOG}"; then
    local _log
    _log=$(sed -n '1,40p' "${_IX_DEBUG_LOG}" 2>/dev/null || true)
    fail "${_name}" "debug log missing '${_needle}' — log: ${_log:0:240}"; return
  fi
  pass "${_name}"
}

assert_log_not_contains() {
  local _name="$1" _needle="$2"
  if [ ! -f "${_IX_DEBUG_LOG:-}" ]; then
    fail "${_name}" "debug log missing at ${_IX_DEBUG_LOG:-<unset>}"; return
  fi
  if grep -Fq -- "$_needle" "${_IX_DEBUG_LOG}"; then
    fail "${_name}" "debug log unexpectedly contains '${_needle}'"; return
  fi
  pass "${_name}"
}

run_ix_hook_decide() {
  local _mode="$1" _content="$2"; shift 2
  _HOOK_EVENT="PreToolUse"
  _RC=0
  _OUT=$(env "$@" bash -c '
    source "'"${HOOKS_DIR}"'/lib/index.sh"
    ix_hook_decide "$1" "$2"
  ' _ "${_mode}" "${_content}" 2>/dev/null) || _RC=$?
  check_host_schema "ix_hook_decide ${_mode}${*:+ $*}"
}

run_ix_hook_fallback() {
  local _mode="$1" _content="$2" _augment="$3"; shift 3
  _HOOK_EVENT="PreToolUse"
  _RC=0
  _OUT=$(env "$@" bash -c '
    source "'"${HOOKS_DIR}"'/lib/index.sh"
    ix_hook_fallback "$1" "$2" "$3"
  ' _ "${_mode}" "${_content}" "${_augment}" 2>/dev/null) || _RC=$?
  check_host_schema "ix_hook_fallback ${_mode}${*:+ $*}"
}

run_ix_query_intent() {
  local _pattern="$1"; shift
  _RC=0
  _OUT=$(env "$@" bash -c '
    source "'"${HOOKS_DIR}"'/lib/index.sh"
    ix_query_intent "$1"
    printf "%s\n" "$QUERY_INTENT"
  ' _ "${_pattern}" 2>/dev/null) || _RC=$?
}

run_ix_looks_like_secret() {
  local _pattern="$1"; shift
  _RC=0
  _OUT=$(env "$@" bash -c '
    source "'"${HOOKS_DIR}"'/lib/index.sh"
    if ix_looks_like_secret "$1"; then
      printf "secret\n"
    else
      printf "not_secret\n"
    fi
  ' _ "${_pattern}" 2>/dev/null) || _RC=$?
}

# ── Minimal "no-tool" fixture (causes hooks to exit early with no output) ─────
_EMPTY_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name": "", "tool_input": {}, "cwd": "/repo"}' > "${_EMPTY_FIXTURE}"

# ── Secret-pattern Grep fixture ───────────────────────────────────────────────
_SECRET_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Grep","tool_input":{"pattern":"sk-abc123456789abcdef012345678901234567890","path":"src/"},"cwd":"/repo"}' \
  > "${_SECRET_FIXTURE}"

# ── Secret bash-grep fixture ──────────────────────────────────────────────────
_SECRET_BASH_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Bash","tool_input":{"command":"grep sk-abc123456789abcdef012345678901234567890 src/"},"cwd":"/repo"}' \
  > "${_SECRET_BASH_FIXTURE}"

# ── Bash grep fixture ─────────────────────────────────────────────────────────
_BASH_GREP_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Bash","tool_input":{"command":"grep -r '\''AuthService'\'' src/"},"cwd":"/repo"}' \
  > "${_BASH_GREP_FIXTURE}"

_BASH_RG_ALT_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"rg -n \"ix_ledger_last_turn|ix_ledger_append\" hooks"},"cwd":"/repo"}' \
  > "${_BASH_RG_ALT_FIXTURE}"

_BASH_CD_RG_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"cd src && rg AuthService"},"cwd":"/repo"}' \
  > "${_BASH_CD_RG_FIXTURE}"

_BASH_SUBSHELL_GREP_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"(cd src; grep -r '\''AuthService'\'' .)"},"cwd":"/repo"}' \
  > "${_BASH_SUBSHELL_GREP_FIXTURE}"

_BASH_PIPELINE_GREP_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"find src -name '\''*.ts'\'' | xargs grep AuthService"},"cwd":"/repo"}' \
  > "${_BASH_PIPELINE_GREP_FIXTURE}"

# ── Bash non-grep fixture ─────────────────────────────────────────────────────
_BASH_LS_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Bash","tool_input":{"command":"ls -la src/"},"cwd":"/repo"}' \
  > "${_BASH_LS_FIXTURE}"

# ── Grep literal/symbol fixtures for E2 ──────────────────────────────────────
_GREP_TODO_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Grep","tool_input":{"pattern":"TODO","path":"src/"},"cwd":"/repo"}' \
  > "${_GREP_TODO_FIXTURE}"

_GREP_PHRASE_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Grep","tool_input":{"pattern":"timeout exceeded","path":"src/"},"cwd":"/repo"}' \
  > "${_GREP_PHRASE_FIXTURE}"

_GREP_DOTTED_SYMBOL_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Grep","tool_input":{"pattern":"auth_middleware.login","path":"src/"},"cwd":"/repo"}' \
  > "${_GREP_DOTTED_SYMBOL_FIXTURE}"

# ── User-prompt fixture for ix-briefing.sh ───────────────────────────────────
_USER_PROMPT_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"test-session-001","prompt":"explain the auth flow"}' > "${_USER_PROMPT_FIXTURE}"

# ── Markdown-file edit fixture (should be skipped by ix-pre-edit.sh) ─────────
_EDIT_MD_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"tool_name":"Edit","tool_input":{"file_path":"/repo/README.md","old_string":"foo","new_string":"bar"},"cwd":"/repo"}' \
  > "${_EDIT_MD_FIXTURE}"

# ═════════════════════════════════════════════════════════════════════════════
# ix-briefing.sh — prompt briefing and model-authored attribution instruction
#
# Fires on: UserPromptSubmit
# Fires by default to inject model-authored ix attribution guidance
# No-ops: IX_ANNOTATE_MODE=off, empty prompt
# Manual smoke test: see SMOKE_TESTS.md § ix-briefing.sh
# ═════════════════════════════════════════════════════════════════════════════
section "ix-briefing.sh"

# By default the briefing is the whole payload: the attribution instruction is
# ~0.9 KB of every prompt, spent so the model can describe work the person just
# watched happen. IX_ANNOTATE_CHANNEL=modelSuffix (or both) asks for it back.
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}"
if [ "${_RC}" -ne 0 ]; then
  fail "briefing/default injects the session briefing" "expected exit 0, got ${_RC}"
elif [ -z "${_OUT}" ]; then
  fail "briefing/default injects the session briefing" "expected JSON output, got nothing"
elif ! echo "${_OUT}" | jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | type == "string")' >/dev/null 2>&1; then
  fail "briefing/default injects the session briefing" "missing hookSpecificOutput.additionalContext for UserPromptSubmit — output: ${_OUT:0:120}"
else
  _ctx=$(echo "${_OUT}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true)
  if [[ "${_ctx}" != *"[ix] Session briefing:"* ]]; then
    fail "briefing/default injects the session briefing" "missing session briefing in additionalContext"
  elif [[ "${_ctx}" == *'must end your response with exactly this final structure and nothing after it:'* ]]; then
    fail "briefing/default injects the session briefing" "model-authored attribution instruction present by default"
  else
    pass "briefing/default injects the session briefing"
  fi
fi

_RC=0
_OUT=$(env \
  TMPDIR="$(mktemp -d -p "${TEST_TMPDIR}")" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  IX_ANNOTATE_MODE="brief" \
  IX_ANNOTATE_CHANNEL="modelSuffix" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-briefing.sh" < "${_USER_PROMPT_FIXTURE}" 2>/dev/null) || _RC=$?
_HOOK_EVENT="UserPromptSubmit"
check_host_schema "ix-briefing.sh IX_ANNOTATE_CHANNEL=modelSuffix"
_ctx=$(echo "${_OUT}" | jq -r 'select(.hookSpecificOutput.hookEventName == "UserPromptSubmit") | .hookSpecificOutput.additionalContext // empty' 2>/dev/null || true)
if [[ "${_ctx}" != *'must end your response with exactly this final structure and nothing after it:'* ]]; then
  fail "briefing/modelSuffix still asks for the Ix section" "missing model-authored Ix section instruction"
elif [[ "${_ctx}" != *'Use 1 or 2 markdown bullets only'* ]]; then
  fail "briefing/modelSuffix still asks for the Ix section" "missing strict Ix bullet-format rule"
else
  pass "briefing/modelSuffix still asks for the Ix section"
fi

# Line breaks reach the model as line breaks. "\n" inside ordinary quotes is a
# backslash and an n in bash, and jq --arg kept both, so the header ran into the
# first briefing line and the attribution rules arrived as one line strewn with
# visible \n markers (#58). The header matters on every channel, including
# systemMessage (the default); the attribution rules only on modelSuffix/both.
_nl=$'\n'
for _ch in systemMessage modelSuffix both; do
  _RC=0
  _OUT=$(env \
    TMPDIR="$(mktemp -d -p "${TEST_TMPDIR}")" \
    IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="off" \
    IX_ANNOTATE_MODE="brief" \
    IX_ANNOTATE_CHANNEL="${_ch}" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-briefing.sh" < "${_USER_PROMPT_FIXTURE}" 2>/dev/null) || _RC=$?
  _HOOK_EVENT="UserPromptSubmit"
  check_host_schema "ix-briefing.sh IX_ANNOTATE_CHANNEL=${_ch} line breaks"
  _ctx=$(echo "${_OUT}" | jq -r 'select(.hookSpecificOutput.hookEventName == "UserPromptSubmit") | .hookSpecificOutput.additionalContext // empty' 2>/dev/null || true)
  if [ -z "${_ctx}" ]; then
    fail "briefing/${_ch}/no literal backslash-n in the context" "expected additionalContext, got: ${_OUT:0:120}"
  elif [[ "${_ctx}" == *'\n'* ]]; then
    fail "briefing/${_ch}/no literal backslash-n in the context" "found backslash-n: $(printf '%s' "${_ctx}" | grep -o '.\{0,30\}\\n.\{0,30\}' | head -3 | tr '\n' '|')"
  else
    pass "briefing/${_ch}/no literal backslash-n in the context"
  fi
  if [[ "${_ctx}" == *"[ix] Session briefing:${_nl}Ix Briefing${_nl}"* ]]; then
    pass "briefing/${_ch}/header and briefing are on separate lines"
  else
    fail "briefing/${_ch}/header and briefing are on separate lines" "context starts: ${_ctx:0:80}"
  fi
  if [ "${_ch}" = "systemMessage" ]; then
    if [[ "${_ctx}" == *'[ix meta] Attribution:'* ]]; then
      fail "briefing/${_ch}/no attribution instruction" "attribution instruction present on systemMessage"
    else
      pass "briefing/${_ch}/no attribution instruction"
    fi
  elif [[ "${_ctx}" == *"${_nl}[ix meta] Attribution:"* ]] \
      && [[ "${_ctx}" == *"nothing after it:${_nl}Ix${_nl}- <short bullet"* ]] \
      && [[ "${_ctx}" == *"${_nl}Example:${_nl}Ix${_nl}- surfaced symbol matches before search${_nl}- flagged edit blast radius before modification" ]]; then
    pass "briefing/${_ch}/attribution instruction is on its own lines"
  else
    fail "briefing/${_ch}/attribution instruction is on its own lines" "instruction not split into lines: ${_ctx: -160}"
  fi
done

run_hook_with_debug_log ix-briefing.sh "${_USER_PROMPT_FIXTURE}"
# The pro probe must run the real command. `ix briefing --help` exits 0 even
# when only the Pro *stub* is registered, so probing with it reported Pro as
# available on every OSS install.
assert_log_not_contains "briefing/pro probe does not use --help" "CMD ix briefing --help"
assert_log_contains "briefing/debug logs briefing command" "CMD ix briefing --format text"

_briefing_repeat_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_HOOK_EVENT="UserPromptSubmit"
_RC=0
_OUT=$(env \
  TMPDIR="${_briefing_repeat_tmp}" \
  IX_HEALTH_CACHE="${_briefing_repeat_tmp}/ix-healthy" \
  IX_MAP_DEBOUNCE_FILE="${_briefing_repeat_tmp}/ix-map-last" \
  IX_MAP_LOCK_PATH="${_briefing_repeat_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  IX_ANNOTATE_MODE="brief" \
  IX_ANNOTATE_CHANNEL="modelSuffix" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-briefing.sh" < "${_USER_PROMPT_FIXTURE}" 2>/dev/null) || _RC=$?
assert_additional_context "briefing/model-authored annotation repeats each turn" "[ix meta] Attribution:"

_RC=0
_OUT=$(env \
  TMPDIR="${_briefing_repeat_tmp}" \
  IX_HEALTH_CACHE="${_briefing_repeat_tmp}/ix-healthy" \
  IX_MAP_DEBOUNCE_FILE="${_briefing_repeat_tmp}/ix-map-last" \
  IX_MAP_LOCK_PATH="${_briefing_repeat_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  IX_ANNOTATE_MODE="brief" \
  IX_ANNOTATE_CHANNEL="modelSuffix" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-briefing.sh" < "${_USER_PROMPT_FIXTURE}" 2>/dev/null) || _RC=$?
# Second prompt, briefing cache fresh, no [ix] lines in it and none sent in the
# turn before (no ledger record): the attribution instruction would apply to
# nothing, so it is not sent (it was, on every prompt, before it went opt-in).
assert_empty "briefing/attribution instruction not sent on a prompt with no [ix] lines"

section "Pro probe"

# A probe that outlives the hook's budget must still leave an answer behind.
# It did not: the timestamp was written only after `ix briefing` returned, so a
# hook killed at its 10s timeout re-probed on the next prompt, and the one after
# that — a stall on every prompt for as long as the backend was slow.
_pro_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_RC=0
_OUT=$(env \
  TMPDIR="${_pro_tmp}" \
  IX_HEALTH_CACHE="${_pro_tmp}/ix-healthy" \
  IX_PRO_PROBE_TIMEOUT=1 \
  IX_MOCK_BRIEFING_SLEEP=6 \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash -c '
    source "'"${HOOKS_DIR}"'/lib/index.sh"
    _t0=$(date +%s)
    ix_health_check
    if ix_check_pro; then printf "pro\n"; else printf "oss\n"; fi
    printf "%s\n" "$(( $(date +%s) - _t0 ))"
    printf "%s\n" "$(cat "${IX_PRO_CACHE}.ts" 2>/dev/null || echo MISSING)"
    printf "%s\n" "$(cat "$IX_HEALTH_CACHE" 2>/dev/null || echo MISSING)"
  ' 2>/dev/null) || _RC=$?

_pro_verdict=$(printf '%s\n' "${_OUT}" | sed -n '1p')
_pro_elapsed=$(printf '%s\n' "${_OUT}" | sed -n '2p')
_pro_stamp=$(printf '%s\n' "${_OUT}" | sed -n '3p')
_pro_health=$(printf '%s\n' "${_OUT}" | sed -n '4p')

if [ "${_RC}" -ne 0 ]; then
  fail "pro-probe/a stalled probe still answers" "expected exit 0, got ${_RC}"
elif [ "${_pro_verdict}" != "oss" ]; then
  fail "pro-probe/a stalled probe still answers" "expected oss, got: ${_pro_verdict}"
else
  pass "pro-probe/a stalled probe still answers"
fi

if [ "${_pro_stamp}" = "MISSING" ] || [ "${_pro_stamp}" != "${_pro_health}" ]; then
  fail "pro-probe/the answer is cached for this health window" \
    "expected the probe stamp to match the health stamp, got '${_pro_stamp}' vs '${_pro_health}'"
else
  pass "pro-probe/the answer is cached for this health window"
fi

# ═════════════════════════════════════════════════════════════════════════════
# ix-briefing.sh — what the briefing costs
# ═════════════════════════════════════════════════════════════════════════════
section "briefing cost"

# text, not json. Nothing downstream parses the briefing — it is injected
# verbatim — and the JSON envelope is pure cost. Measured on a real graph:
# json 4,350 bytes vs text 1,283.
_BFR_TMP=$(mktemp -d -p "${TEST_TMPDIR}")
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
  IX_DEBUG="1" IX_DEBUG_LOG="${_BFR_TMP}/debug.log"
if ! grep -q "ix briefing --format text" "${_BFR_TMP}/debug.log" 2>/dev/null; then
  fail "briefing/asks for text" "expected --format text in the logged command"
elif grep -q "ix briefing --format json" "${_BFR_TMP}/debug.log" 2>/dev/null; then
  fail "briefing/asks for text" "still asking for json"
else
  pass "briefing/asks for text"
fi

# A briefing whose every section is empty is a header and a revision number. It
# tells the model nothing it can act on, so nothing is sent: no "Pro is
# available" line either (skills/shared.md reads no briefing as nothing on record).
_BFR_EMPTY=$(mktemp -d -p "${TEST_TMPDIR}")
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
  IX_ANNOTATE_MODE="off" \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt" \
  TMPDIR="${_BFR_EMPTY}"
_ctx=$(echo "${_OUT}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true)
if [ "${_RC}" -eq 0 ] && [ -z "${_ctx}" ]; then
  pass "briefing/an empty briefing injects nothing"
else
  fail "briefing/an empty briefing injects nothing" "got: ${_OUT:0:160}"
fi

# ...but it must still hold the TTL. Caching only non-empty content means a
# project with nothing to report re-runs `ix briefing` on every single prompt —
# the same shape as the Pro-probe bug, in a second place.
_BFR_TTL=$(mktemp -d -p "${TEST_TMPDIR}")
# The cache is per user and per project root: ${TMPDIR}/ix-plugin-cache-<uid>/
# briefing-<hash of root>. A payload cwd outside any git repo is its own root.
_BFR_TTL_PROJ="${_BFR_TTL}/project"
mkdir -p "${_BFR_TTL_PROJ}"
_BFR_TTL_INPUT="${_BFR_TTL}/prompt.json"
jq -cn --arg cwd "${_BFR_TTL_PROJ}" \
  '{"session_id":"test-session-001","prompt":"explain the auth flow","cwd":$cwd}' > "${_BFR_TTL_INPUT}"
_BFR_TTL_CACHE="${_BFR_TTL}/ix-plugin-cache-$(id -u)/briefing-$(
  TMPDIR="${_BFR_TTL}/hash" bash -c 'mkdir -p "$TMPDIR"; source "$1/lib/index.sh"; hash_string "$2"' \
    _ "${HOOKS_DIR}" "${_BFR_TTL_PROJ}" 2>/dev/null)"
_RC=0
_OUT=$(env TMPDIR="${_BFR_TTL}" \
  IX_HEALTH_CACHE="${_BFR_TTL}/ix-healthy" \
  IX_LEDGER_MODE="off" IX_ERROR_MODE="off" \
  IX_ANNOTATE_MODE="off" \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-briefing.sh" < "${_BFR_TTL_INPUT}" 2>/dev/null) || _RC=$?
_HOOK_EVENT="UserPromptSubmit"
check_host_schema "ix-briefing.sh empty briefing"
if [ "${_RC}" -ne 0 ]; then
  fail "briefing/an empty briefing still holds the TTL" "expected exit 0, got ${_RC}"
elif [ ! -f "${_BFR_TTL_CACHE}" ]; then
  fail "briefing/an empty briefing still holds the TTL" \
    "expected ${_BFR_TTL_CACHE#"${_BFR_TTL}"/} to be stamped so the next prompt does not re-run ix briefing — have: $(cd "${_BFR_TTL}" && find . -name 'briefing-*' | tr '\n' ' ')"
elif ! head -1 "${_BFR_TTL_CACHE}" | grep -qE '^[0-9]+$'; then
  fail "briefing/an empty briefing still holds the TTL" "cache does not start with a timestamp"
else
  pass "briefing/an empty briefing still holds the TTL"
fi

# A project with a long plan list should not run away with the prompt.
_BFR_BIG=$(mktemp -d -p "${TEST_TMPDIR}")
_BIG_FIXTURE="${_BFR_BIG}/big.txt"
{
  echo "Ix Briefing"
  echo "  Revision: 1"
  echo ""
  echo "Plans (400)"
  for _i in $(seq 1 400); do echo "  > plan ${_i} with a reasonably long descriptive title"; done
} > "${_BIG_FIXTURE}"
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
  IX_ANNOTATE_MODE="off" \
  IX_BRIEFING_MAX_CHARS="512" \
  IX_MOCK_BRIEFING_FILE="${_BIG_FIXTURE}"
_ctx=$(echo "${_OUT}" | jq -r 'select(.hookSpecificOutput.hookEventName == "UserPromptSubmit") | .hookSpecificOutput.additionalContext // empty' 2>/dev/null || true)
if [ -z "${_ctx}" ]; then
  fail "briefing/caps a runaway briefing" "expected hookSpecificOutput.additionalContext for UserPromptSubmit, got: ${_OUT:0:120}"
elif [ "${#_ctx}" -gt 700 ]; then
  fail "briefing/caps a runaway briefing" "expected ~512 chars plus a marker, got ${#_ctx}"
elif [[ "${_ctx}" != *"truncated"* ]]; then
  fail "briefing/caps a runaway briefing" "truncated without saying so"
else
  pass "briefing/caps a runaway briefing"
fi

# ── Parse events are not a briefing ──────────────────────────────────────────
# What a Pro install usually answers with: a header, a stale-graph warning and
# "Recent Changes" made only of `rev N Parsed <file>` rows. No command, no
# guidance, and a reason not to trust the graph. Not injected; the TTL holds.
_bfr_ctx() { echo "${_OUT}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true; }

run_hook_with_debug_log ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
  IX_ANNOTATE_MODE="off" \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_parsed_changes_only.txt"
if [ "${_RC}" -ne 0 ]; then
  fail "briefing/parse events alone are not injected" "expected exit 0, got ${_RC}"
elif [ -n "$(_bfr_ctx)" ]; then
  fail "briefing/parse events alone are not injected" "expected nothing injected, got: ${_OUT:0:160}"
else
  pass "briefing/parse events alone are not injected"
fi
assert_log_contains "briefing/parse events alone are logged as a SKIP" \
  "SKIP briefing (no goals, plans, decisions or bugs)"
_bfr_cache=$(find "$(dirname "${_IX_DEBUG_LOG}")" -name 'briefing-*' -type f | head -1)
if [ -n "${_bfr_cache}" ] && [ "$(wc -l < "${_bfr_cache}" | tr -d ' ')" -eq 1 ] \
    && head -1 "${_bfr_cache}" | grep -qE '^[0-9]+$'; then
  pass "briefing/parse events alone still hold the TTL"
else
  fail "briefing/parse events alone still hold the TTL" "cache: ${_bfr_cache:-<none>}"
fi

assert_log_not_contains "briefing/nothing dropped from a skipped briefing" \
  "DROP briefing Recent Changes"

# A briefing that failed (here: cut off by its timeout) injects nothing, as an
# empty one does.
if command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1; then
  run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
    IX_ANNOTATE_MODE="off" IX_BRIEFING_TIMEOUT="1" IX_MOCK_BRIEFING_SLEEP="3" \
    IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
  if [ "${_RC}" -eq 0 ] && [ -z "$(_bfr_ctx)" ]; then
    pass "briefing/a failed briefing injects nothing"
  else
    fail "briefing/a failed briefing injects nothing" "got: ${_OUT:0:160}"
  fi
fi

# With goals and decisions, the briefing goes in, minus a Recent Changes
# section that is only parse events. The stale line stays with it.
run_hook_with_debug_log ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
  IX_ANNOTATE_MODE="off" \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_goals_parsed_changes.txt"
_ctx=$(_bfr_ctx)
_expected="[ix] Session briefing:
Ix Briefing
  Revision: 2742
  Last ingest: 2026-09-19T05:16:26.352Z
  ⚠ Graph is stale (last ingest 3 days ago)

Goals (1)
  ◆ Mock goal

Recent Decisions (1)
  ◇ Mock decision"
if [ "${_RC}" -ne 0 ]; then
  fail "briefing/parse-only Recent Changes dropped from a kept briefing" "expected exit 0, got ${_RC}"
elif [ "${_ctx}" = "${_expected}" ]; then
  pass "briefing/parse-only Recent Changes dropped from a kept briefing"
else
  fail "briefing/parse-only Recent Changes dropped from a kept briefing" "got: ${_ctx}"
fi
assert_log_contains "briefing/a dropped Recent Changes section is logged" \
  "DROP briefing Recent Changes (parse events only)"

# A Recent Changes section with one row that is not a parse event is a real
# change: kept verbatim.
run_hook_with_debug_log ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
  IX_ANNOTATE_MODE="off" \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_goals_real_changes.txt"
_ctx=$(_bfr_ctx)
if [ "${_RC}" -ne 0 ]; then
  fail "briefing/Recent Changes with a real change kept verbatim" "expected exit 0, got ${_RC}"
elif [ "${_ctx}" = "[ix] Session briefing:"$'\n'"$(cat "${FX_IX}/briefing_goals_real_changes.txt")" ]; then
  pass "briefing/Recent Changes with a real change kept verbatim"
else
  fail "briefing/Recent Changes with a real change kept verbatim" "got: ${_ctx}"
fi
assert_log_not_contains "briefing/no DROP logged when nothing is dropped" \
  "DROP briefing Recent Changes"

# The cap applies to what is sent: parse events dropped first do not count.
{
  echo "Ix Briefing"
  echo "  Revision: 1"
  echo ""
  echo "Goals (1)"
  echo "  ◆ Mock goal"
  echo ""
  echo "Recent Changes (100)"
  for _i in $(seq 1 100); do echo "  rev ${_i} Parsed src/module_${_i}/a_reasonably_long_file_name.ts"; done
} > "${_BFR_BIG}/parsed.txt"
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" \
  IX_ANNOTATE_MODE="off" \
  IX_BRIEFING_MAX_CHARS="512" \
  IX_MOCK_BRIEFING_FILE="${_BFR_BIG}/parsed.txt"
_ctx=$(_bfr_ctx)
if [[ "${_ctx}" == *"Mock goal" ]] && [[ "${_ctx}" != *"truncated"* ]] && [[ "${_ctx}" != *"Parsed"* ]]; then
  pass "briefing/cap applies after parse events are dropped"
else
  fail "briefing/cap applies after parse events are dropped" "got: ${_ctx:0:200}"
fi

# Only where the platform can enforce a bound. On a stock macOS there is no
# `timeout`, and the stickiness above is what keeps the cost to one prompt.
if command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1; then
  if [ "${_pro_elapsed:-99}" -ge 5 ]; then
    fail "pro-probe/the probe is bounded" "expected the probe to be cut short, took ${_pro_elapsed}s"
  else
    pass "pro-probe/the probe is bounded"
  fi
fi

# A probe that answers normally is still recorded as Pro.
_pro_ok_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_RC=0
_OUT=$(env \
  TMPDIR="${_pro_ok_tmp}" \
  IX_HEALTH_CACHE="${_pro_ok_tmp}/ix-healthy" \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash -c '
    source "'"${HOOKS_DIR}"'/lib/index.sh"
    ix_health_check
    if ix_check_pro; then printf "pro\n"; else printf "oss\n"; fi
  ' 2>/dev/null) || _RC=$?
if [ "${_RC}" -ne 0 ]; then
  fail "pro-probe/a healthy probe reports pro" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "pro" ]; then
  fail "pro-probe/a healthy probe reports pro" "expected pro, got: ${_OUT}"
else
  pass "pro-probe/a healthy probe reports pro"
fi

# ═════════════════════════════════════════════════════════════════════════════
# ix-intercept.sh — Grep and Glob
#
# Fires on: PreToolUse(Grep), PreToolUse(Glob)
#
# Grep — fires when: pattern is a symbol name (CamelCase, dotted, identifier)
#   Correct input:  {"pattern":"AuthService","path":"src/"}  → block or augment
#   No-op inputs:   "TODO", "timeout exceeded", regex like \w+\.ts$ → literal intent
#   Expected stderr (block): ix locate 'AuthService' → AuthService at src/auth.ts [BLOCKED]
#   Expected stderr (augment): ix locate + callers: 'AuthService' → ...
#
# Glob — fires when: pattern has path structure (e.g. hooks/**/*.sh)
#   Correct input:  {"pattern":"hooks/**/*.sh","path":"/repo"} → block or augment
#   No-op inputs:   bare extension glob "*.ts" → literal glob pattern
#   Expected stderr (block): ix inventory: 'hooks/**/*.sh' in /repo → N entities [BLOCKED]
#
# Manual smoke test: see SMOKE_TESTS.md § ix-intercept.sh
# ═════════════════════════════════════════════════════════════════════════════
section "ix-intercept.sh"

run_ix_hook_decide block "test reason"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_hook_decide legacy block" "expected exit 0, got ${_RC}"
elif [ -z "${_OUT}" ]; then
  fail "lib/ix_hook_decide legacy block" "expected JSON output, got nothing"
elif ! echo "${_OUT}" | jq -e '.decision == "block" and .reason == "test reason"' >/dev/null 2>&1; then
  fail "lib/ix_hook_decide legacy block" "unexpected output: ${_OUT:0:120}"
else
  pass "lib/ix_hook_decide legacy block"
fi

run_ix_hook_decide block "test reason" IX_HOOK_OUTPUT_STYLE=structured
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_hook_decide structured block" "expected exit 0, got ${_RC}"
elif [ -z "${_OUT}" ]; then
  fail "lib/ix_hook_decide structured block" "expected JSON output, got nothing"
elif ! echo "${_OUT}" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and .hookSpecificOutput.permissionDecision == "deny" and .hookSpecificOutput.permissionDecisionReason == "test reason"' >/dev/null 2>&1; then
  fail "lib/ix_hook_decide structured block" "unexpected output: ${_OUT:0:140}"
else
  pass "lib/ix_hook_decide structured block"
fi

run_ix_hook_fallback block "" "[ix fallback] augment context"
assert_additional_context "lib/ix_hook_fallback block degrades to augment" "[ix fallback]"

run_ix_hook_fallback augment "" ""
assert_empty "lib/ix_hook_fallback augment degrades to allow"

run_ix_query_intent "TODO"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_query_intent TODO literal" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "literal" ]; then
  fail "lib/ix_query_intent TODO literal" "expected literal, got: ${_OUT}"
else
  pass "lib/ix_query_intent TODO literal"
fi

run_ix_query_intent "timeout exceeded"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_query_intent phrase literal" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "literal" ]; then
  fail "lib/ix_query_intent phrase literal" "expected literal, got: ${_OUT}"
else
  pass "lib/ix_query_intent phrase literal"
fi

run_ix_query_intent "AuthService"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_query_intent symbol" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "symbol" ]; then
  fail "lib/ix_query_intent symbol" "expected symbol, got: ${_OUT}"
else
  pass "lib/ix_query_intent symbol"
fi

run_ix_query_intent "auth_middleware.login"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_query_intent dotted symbol" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "symbol" ]; then
  fail "lib/ix_query_intent dotted symbol" "expected symbol, got: ${_OUT}"
else
  pass "lib/ix_query_intent dotted symbol"
fi

run_ix_query_intent '\w+\.ts$'
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_query_intent regex literal" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "literal" ]; then
  fail "lib/ix_query_intent regex literal" "expected literal, got: ${_OUT}"
else
  pass "lib/ix_query_intent regex literal"
fi

run_ix_looks_like_secret "sk-abc123456789abcdef012345678901234567890"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_looks_like_secret known prefix" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "secret" ]; then
  fail "lib/ix_looks_like_secret known prefix" "expected secret, got: ${_OUT}"
else
  pass "lib/ix_looks_like_secret known prefix"
fi

run_ix_looks_like_secret "ghp_abcdefghijklmnop1234567890abcdef"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_looks_like_secret github prefix" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "secret" ]; then
  fail "lib/ix_looks_like_secret github prefix" "expected secret, got: ${_OUT}"
else
  pass "lib/ix_looks_like_secret github prefix"
fi

run_ix_looks_like_secret "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_looks_like_secret jwt prefix" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "secret" ]; then
  fail "lib/ix_looks_like_secret jwt prefix" "expected secret, got: ${_OUT}"
else
  pass "lib/ix_looks_like_secret jwt prefix"
fi

run_ix_looks_like_secret "da39a3ee5e6b4b0d3255bfef95601890afd80709"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_looks_like_secret sha1-ish token" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "secret" ]; then
  fail "lib/ix_looks_like_secret sha1-ish token" "expected secret, got: ${_OUT}"
else
  pass "lib/ix_looks_like_secret sha1-ish token"
fi

run_ix_looks_like_secret "550e8400-e29b-41d4-a716-446655440000"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_looks_like_secret uuid-like token" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "secret" ]; then
  fail "lib/ix_looks_like_secret uuid-like token" "expected secret, got: ${_OUT}"
else
  pass "lib/ix_looks_like_secret uuid-like token"
fi

run_ix_looks_like_secret "abcdefghijklmnopqrstuvwxyzabcdefgh"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_looks_like_secret lowercase alpha token" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "secret" ]; then
  fail "lib/ix_looks_like_secret lowercase alpha token" "expected secret, got: ${_OUT}"
else
  pass "lib/ix_looks_like_secret lowercase alpha token"
fi

run_ix_looks_like_secret "ix_ledger_last_turn|ix_ledger_append"
if [ "${_RC}" -ne 0 ]; then
  fail "lib/ix_looks_like_secret snake-case alternation" "expected exit 0, got ${_RC}"
elif [ "${_OUT}" != "not_secret" ]; then
  fail "lib/ix_looks_like_secret snake-case alternation" "expected not_secret, got: ${_OUT}"
else
  pass "lib/ix_looks_like_secret snake-case alternation"
fi

# ── `ix locate --format json` fixtures match what the CLI prints ─────────────
# Ix CLI 0.12.1 prints LocateOutput: resolvedTarget {id, kind, name, path} (null
# when nothing was picked), lineRange, container, systemPath (an array, or null
# on an ambiguous or missed name), diagnostics, hasMapData, stale, and
# resolutionMode -- which these fixtures leave out on an exact name match and
# set to preferred-kind, scored, ambiguous, heuristic or none (a miss) otherwise
# (later releases add fuzzy; "exact" is accepted should a release print it). An
# ambiguous name adds candidates; later releases also give it an error code and
# message. Nothing else -- in particular no `confidence`, which the hooks once
# gated on and the CLI never printed. This shape is what the fixtures record; no
# test here or in tests/test_real_ix.sh has checked it against a resolving real
# `ix locate`, so ix_locate_confident also reads a resolutionMode nested in
# resolvedTarget (the shape `ix callers` prints) and checks an unlabelled match
# by name rather than trusting a missing mode.
for _fx in "${FX_IX}"/locate_*.json; do
  _bad=$(jq -r '
    (keys - ["resolvedTarget", "resolutionMode", "lineRange", "container", "systemPath",
             "diagnostics", "hasMapData", "stale", "candidates", "code", "message"])
    + (. as $o | ["resolvedTarget", "systemPath", "diagnostics"] | map(select(. as $k | $o | has($k) | not)) | map("<missing " + . + ">"))
    + (if (.resolvedTarget | type) == "object" then (.resolvedTarget | keys - ["id", "kind", "name", "path"] | map("resolvedTarget." + .))
       elif .resolvedTarget == null then [] else ["<resolvedTarget not an object>"] end)
    + (if (.systemPath | type) == "array" or .systemPath == null then [] else ["<systemPath not an array or null>"] end)
    + (if has("resolutionMode") | not then []
       elif (.resolutionMode | IN("exact", "preferred-kind", "scored", "ambiguous", "heuristic", "none", "fuzzy")) then []
       else ["<resolutionMode " + (.resolutionMode | tostring) + " is not one ix locate prints>"] end)
    + (if (has("candidates") or has("code")) and .resolutionMode != "ambiguous" then ["<ambiguity record without resolutionMode ambiguous>"] else [] end)
    + ([.. | objects | keys[] | select(. == "confidence")] | unique | map("<confidence>"))
    | join(", ")' "$_fx" 2>&1)
  if [ -z "$_bad" ]; then
    pass "fixture/$(basename "$_fx") has only keys ix locate prints"
  else
    fail "fixture/$(basename "$_fx") has only keys ix locate prints" "unexpected: ${_bad}"
  fi
done
# tests/test_real_ix.sh fakes `ix locate` (no backend there can resolve one);
# its output must be one of the fixtures checked above, not inline JSON.
if grep -q 'fixtures/ix_outputs/locate_compute_total.json' "${TESTS_DIR}/test_real_ix.sh" && \
   ! grep -q '"confidence"' "${TESTS_DIR}/test_real_ix.sh"; then
  pass "real-ix locate shim prints a checked fixture"
else
  fail "real-ix locate shim prints a checked fixture" "tests/test_real_ix.sh inlines its own locate output"
fi
# The fixtures' shape for an exact match -- no resolutionMode -- is the one
# every positive hook test runs on, so the name-checked default stays pinned.
if jq -e 'has("resolutionMode") | not' "${FX_IX}/locate_resolved.json" >/dev/null; then
  pass "fixture/locate_resolved.json is an exact match without resolutionMode"
else
  fail "fixture/locate_resolved.json is an exact match without resolutionMode" "$(cat "${FX_IX}/locate_resolved.json")"
fi

# ix_locate_confident: which resolutionMode values name one definition.
_lc_target='"resolvedTarget":{"id":"x","kind":"class","name":"AuthService","path":"src/auth.ts"},"systemPath":[],"diagnostics":[]'
for _case in "<none>:yes" "exact:yes" "preferred-kind:yes" "scored:no" "heuristic:no" \
             "ambiguous:no" "fuzzy:no" "none:no" "some-future-mode:no"; do
  _mode=${_case%%:*}; _want=${_case##*:}
  if [ "$_mode" = "<none>" ]; then _body="{${_lc_target}}"
  else _body="{${_lc_target},\"resolutionMode\":\"${_mode}\"}"; fi
  _got=$(bash -c 'source "$1/ix-lib.sh"; ix_locate_confident "$2" AuthService && echo yes || echo no' _ "$HOOKS_DIR" "$_body" 2>/dev/null)
  if [ "$_got" = "$_want" ]; then
    pass "lib/ix_locate_confident resolutionMode ${_mode} -> ${_want}"
  else
    fail "lib/ix_locate_confident resolutionMode ${_mode} -> ${_want}" "got '${_got}'"
  fi
done
# A named target turned down only for its mode is logged, so a CLI that labels
# an exact match differently is visible in IX_DEBUG_LOG rather than silent.
_lc_log=$(mktemp)
for _case in "scored:1" "some-future-mode:1" "<none>:0" "preferred-kind:0"; do
  _mode=${_case%%:*}; _want=${_case##*:}
  if [ "$_mode" = "<none>" ]; then _body="{${_lc_target}}"
  else _body="{${_lc_target},\"resolutionMode\":\"${_mode}\"}"; fi
  : > "$_lc_log"
  IX_DEBUG_LOG="$_lc_log" bash -c 'source "$1/ix-lib.sh"; ix_locate_confident "$2" AuthService' _ "$HOOKS_DIR" "$_body" >/dev/null 2>&1
  _got=$(grep -c "LOCATE target not used: resolutionMode=${_mode}" "$_lc_log")
  if [ "$_got" = "$_want" ]; then
    pass "lib/ix_locate_confident logs a turned-down mode ${_mode}: ${_want}"
  else
    fail "lib/ix_locate_confident logs a turned-down mode ${_mode}: ${_want}" "log: $(cat "$_lc_log")"
  fi
done
rm -f "$_lc_log"
# The verdict and LOC_MODE come out of one jq pass; LOC_MODE is the mode as
# printed, empty when there is none, whatever the verdict.
for _case in "<none>:" "exact:exact" "preferred-kind:preferred-kind" "scored:scored" "ambiguous:ambiguous"; do
  _mode=${_case%%:*}; _want=${_case#*:}
  if [ "$_mode" = "<none>" ]; then _body="{${_lc_target}}"
  else _body="{${_lc_target},\"resolutionMode\":\"${_mode}\"}"; fi
  _got=$(bash -c 'source "$1/ix-lib.sh"; ix_locate_confident "$2" AuthService; printf "[%s]" "$LOC_MODE"' _ "$HOOKS_DIR" "$_body" 2>/dev/null)
  if [ "$_got" = "[${_want}]" ]; then
    pass "lib/ix_locate_confident sets LOC_MODE for ${_mode}: [${_want}]"
  else
    fail "lib/ix_locate_confident sets LOC_MODE for ${_mode}: [${_want}]" "got '${_got}'"
  fi
done
_got=$(bash -c 'source "$1/ix-lib.sh"; ix_locate_confident "not json" && echo yes || echo "no[$LOC_MODE]"' _ "$HOOKS_DIR" 2>/dev/null)
if [ "$_got" = "no[]" ]; then
  pass "lib/ix_locate_confident rejects unparseable output with an empty LOC_MODE"
else
  fail "lib/ix_locate_confident rejects unparseable output with an empty LOC_MODE" "got '${_got}'"
fi
# Which modes the real CLI prints, and where, is known only from fixtures, so
# the gate does not take a missing mode on trust: an unlabelled target passes
# only when its name is the one searched for (or the last segment of a dotted,
# `::`, `#` or `/` name), and a mode nested in resolvedTarget (the shape
# `ix callers` prints) is read when the top level has none. Cases are
# "<query>|<body>|<verdict>|<LOC_MODE>|<LOC_EXACT>".
_lc_nested() { printf '{"resolvedTarget":{"id":"x","kind":"class","name":"%s","path":"src/auth.ts","resolutionMode":"%s"},"systemPath":[],"diagnostics":[]}' "$1" "$2"; }
_lc_plain() { printf '{"resolvedTarget":{"id":"x","kind":"class","name":"%s","path":"src/auth.ts"},"systemPath":[],"diagnostics":[]}' "$1"; }
_lc_top() { printf '{"resolvedTarget":{"id":"x","kind":"class","name":"%s","path":"src/auth.ts"},"resolutionMode":"%s","systemPath":[],"diagnostics":[]}' "$1" "$2"; }
for _case in \
    "AuthService|$(_lc_plain AuthService)|yes||1" \
    "|$(_lc_plain AuthService)|no||0" \
    "AuthServ|$(_lc_plain AuthService)|no||0" \
    "authservice|$(_lc_plain AuthService)|no||0" \
    "AuthService|$(_lc_plain AuthServiceImpl)|no||0" \
    "auth.AuthService|$(_lc_plain AuthService)|yes||1" \
    "auth::AuthService|$(_lc_plain AuthService)|yes||1" \
    "Auth#AuthService|$(_lc_plain AuthService)|yes||1" \
    "AuthService.login|$(_lc_plain AuthService)|no||0" \
    "AuthService|$(_lc_top AuthService exact)|yes|exact|1" \
    "Other|$(_lc_top AuthService exact)|yes|exact|0" \
    "AuthService|$(_lc_top AuthService preferred-kind)|yes|preferred-kind|0" \
    "AuthService|$(_lc_nested AuthService fuzzy)|no|fuzzy|0" \
    "AuthService|$(_lc_nested AuthService scored)|no|scored|0" \
    "AuthService|$(_lc_nested AuthService exact)|yes|exact|1" \
    "AuthService|$(_lc_nested AuthService preferred-kind)|yes|preferred-kind|0"; do
  IFS='|' read -r _q _body _want _wmode _wexact <<< "$_case"
  _got=$(bash -c 'source "$1/ix-lib.sh"; if ix_locate_confident "$2" "$3"; then v=yes; else v=no; fi; printf "%s|%s|%s" "$v" "$LOC_MODE" "$LOC_EXACT"' \
    _ "$HOOKS_DIR" "$_body" "$_q" 2>/dev/null)
  _label="lib/ix_locate_confident query '${_q}' on $(printf '%s' "$_body" | jq -c '[.resolvedTarget.name, (.resolutionMode // .resolvedTarget.resolutionMode)]')"
  if [ "$_got" = "${_want}|${_wmode}|${_wexact}" ]; then
    pass "${_label} -> ${_want}|${_wmode}|${_wexact}"
  else
    fail "${_label} -> ${_want}|${_wmode}|${_wexact}" "got '${_got}'"
  fi
done
# An unlabelled target turned down for its name is logged too.
_lc_log=$(mktemp)
IX_DEBUG_LOG="$_lc_log" bash -c 'source "$1/ix-lib.sh"; ix_locate_confident "$2" AuthService' _ "$HOOKS_DIR" "$(_lc_plain AuthServiceImpl)" >/dev/null 2>&1
if grep -q "LOCATE target not used: no resolutionMode and name is not 'AuthService'" "$_lc_log"; then
  pass "lib/ix_locate_confident logs an unlabelled target whose name is not the query"
else
  fail "lib/ix_locate_confident logs an unlabelled target whose name is not the query" "log: $(cat "$_lc_log")"
fi
rm -f "$_lc_log"
for _fx in locate_candidates.json locate_ambiguous_target.json locate_none.json; do
  _got=$(bash -c 'source "$1/ix-lib.sh"; ix_locate_confident "$(cat "$2")" && echo yes || echo no' _ "$HOOKS_DIR" "${FX_IX}/${_fx}" 2>/dev/null)
  if [ "$_got" = "no" ]; then
    pass "lib/ix_locate_confident rejects ${_fx%.json}"
  else
    fail "lib/ix_locate_confident rejects ${_fx%.json}" "got '${_got}'"
  fi
done
# And no hook reads a confidence ix locate does not print. (A resolutionMode
# nested in resolvedTarget is read on purpose: see the cases above.)
if grep -nE '\.confidence' "${HOOKS_DIR}/ix-lib.sh" "${HOOKS_DIR}/ix-intercept.sh" "${HOOKS_DIR}/ix-bash.sh" \
     | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' >/dev/null; then
  fail "locate readers read no confidence" \
    "$(grep -nE '\.confidence' "${HOOKS_DIR}/ix-lib.sh" "${HOOKS_DIR}/ix-intercept.sh" "${HOOKS_DIR}/ix-bash.sh" | head -3)"
else
  pass "locate readers read no confidence"
fi

# Plain symbol → high-confidence exact match. The answer is injected either
# way; IX_BLOCK_ON_HIGH_CONFIDENCE decides whether the native Grep is also
# denied, and it is off by default (denying costs a whole turn to save a call).
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json"
assert_additional_context "intercept/grep plain symbol augments by default" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; called from 4 places"

run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_block_decision "intercept/grep plain symbol blocks when asked to" "Next: ix read AuthService | ix explain AuthService"

# Issue #60: the augment path injects the definition and its callers only, so
# `ix text` (a ripgrep over the workspace) is never run for it. Only the block
# branch, whose reason replaces the Grep's own results, still asks for it.
_ICPT_CALLS="${TEST_TMPDIR}/intercept-calls.log"
: > "${_ICPT_CALLS}"
run_hook_with_debug_log ix-intercept.sh "${FX_IN}/grep_plain.json" IX_MOCK_CALL_LOG="${_ICPT_CALLS}"
assert_additional_context "intercept/augment without ix text still names the definition" \
  "is defined at src/auth.ts"
assert_log_not_contains "intercept/augment logs no ix text command" "CMD ix text"
assert_log_contains "intercept/augment logs ix locate" "CMD ix locate AuthService --format json"
if grep -q '^text ' "${_ICPT_CALLS}"; then
  fail "intercept/augment never runs ix text" "calls: $(tr '\n' ';' < "${_ICPT_CALLS}")"
else
  pass "intercept/augment never runs ix text"
fi

: > "${_ICPT_CALLS}"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1 \
  IX_MOCK_CALL_LOG="${_ICPT_CALLS}"
assert_block_decision "intercept/block reason keeps the text-hit line" \
  "4 text hits in auth.ts, auth.ts, auth.test.ts"
if grep -qx 'text AuthService --limit 15 --format json --path src/' "${_ICPT_CALLS}"; then
  pass "intercept/block runs ix text with the Grep's path"
else
  fail "intercept/block runs ix text with the Grep's path" "calls: $(tr '\n' ';' < "${_ICPT_CALLS}")"
fi

# A locate that does not block must not pay for ix text either: a turned-down
# resolutionMode (fuzzy) stays silent, and a preferred-kind one is injected but
# never denied.
: > "${_ICPT_CALLS}"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1 \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_fuzzy.json" IX_MOCK_CALL_LOG="${_ICPT_CALLS}"
assert_empty "intercept/fuzzy locate with blocking on stays silent"
if ! grep -q '^locate ' "${_ICPT_CALLS}"; then
  fail "intercept/fuzzy locate was asked" "calls: $(tr '\n' ';' < "${_ICPT_CALLS}")"
elif grep -q '^text ' "${_ICPT_CALLS}"; then
  fail "intercept/no block, no ix text" "calls: $(tr '\n' ';' < "${_ICPT_CALLS}")"
else
  pass "intercept/no block, no ix text"
fi

: > "${_ICPT_CALLS}"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1 \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_preferred_kind.json" IX_MOCK_CALL_LOG="${_ICPT_CALLS}"
assert_additional_context "intercept/preferred-kind with blocking on augments" "is defined at"
if grep -q '^text ' "${_ICPT_CALLS}"; then
  fail "intercept/preferred-kind augment runs no ix text" "calls: $(tr '\n' ';' < "${_ICPT_CALLS}")"
else
  pass "intercept/preferred-kind augment runs no ix text"
fi

# `ix locate` runs under the same bound as in ix-bash.sh: a hung locate costs
# IX_LOCATE_TIMEOUT, not the whole hook timeout, and the Grep answers alone.
if command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1; then
  _icpt_t0=$(date +%s)
  run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_MOCK_LOCATE_SLEEP=5 IX_LOCATE_TIMEOUT=1
  _icpt_dt=$(( $(date +%s) - _icpt_t0 ))
  assert_empty "intercept/hung ix locate stays silent"
  if [ "${_icpt_dt}" -lt 4 ]; then
    pass "intercept/ix locate is bounded by IX_LOCATE_TIMEOUT"
  else
    fail "intercept/ix locate is bounded by IX_LOCATE_TIMEOUT" "hook took ${_icpt_dt}s"
  fi

  # The block branch's `ix text` has its own short bound; an overrun only
  # drops the text-hit line, the Grep is still denied with the definition.
  _icpt_t0=$(date +%s)
  run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1 \
    IX_MOCK_TEXT_SLEEP=5 IX_TEXT_TIMEOUT=1
  _icpt_dt=$(( $(date +%s) - _icpt_t0 ))
  assert_block_decision "intercept/hung ix text still blocks with the definition" \
    "Found: AuthService (class) at src/auth.ts"
  if printf '%s' "${_OUT}" | grep -q "text hits"; then
    fail "intercept/hung ix text leaves out the text-hit line" "got: ${_OUT}"
  else
    pass "intercept/hung ix text leaves out the text-hit line"
  fi
  if [ "${_icpt_dt}" -lt 4 ]; then
    pass "intercept/block ix text is bounded by IX_TEXT_TIMEOUT"
  else
    fail "intercept/block ix text is bounded by IX_TEXT_TIMEOUT" "hook took ${_icpt_dt}s"
  fi
fi

# TODO marker → literal search, hook stays silent
run_hook ix-intercept.sh "${_GREP_TODO_FIXTURE}"
assert_empty "intercept/grep TODO literal"

# Phrase search → literal search, hook stays silent
run_hook ix-intercept.sh "${_GREP_PHRASE_FIXTURE}"
assert_empty "intercept/grep phrase literal"

# Dotted symbol → still treated as symbol lookup and blocks on an exact match
# of its last segment.
_LOCATE_LOGIN_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq '.resolvedTarget.name = "login" | .resolvedTarget.kind = "method"' "${FX_IX}/locate_resolved.json" > "${_LOCATE_LOGIN_FIXTURE}"
run_hook ix-intercept.sh "${_GREP_DOTTED_SYMBOL_FIXTURE}" IX_BLOCK_ON_HIGH_CONFIDENCE=1 \
  IX_MOCK_LOCATE_FILE="${_LOCATE_LOGIN_FIXTURE}"
assert_block_decision "intercept/grep dotted symbol blocks" "Found: login (method) at src/auth.ts"
# An unlabelled target with some other name is not an exact match, whatever the
# missing mode suggests: silent, never denied.
run_hook ix-intercept.sh "${_GREP_DOTTED_SYMBOL_FIXTURE}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_empty "intercept/unlabelled target named otherwise is never denied"

# Regex pattern → literal search, hook stays silent
run_hook ix-intercept.sh "${FX_IN}/grep_regex.json"
assert_empty "intercept/grep regex literal"

# Candidates but no one definition → nothing the Grep's own results lack:
# silent, the native Grep answers.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_candidates.json"
assert_empty "intercept/candidates without one definition stay silent"

# ── Ix#539: `ix locate` exiting non-zero while still printing a body ──────────
# An unresolved target is about to exit non-zero with its JSON payload intact.
# The hook must keep using that payload, and must not record it as a locate
# failure -- otherwise every symbol a user asks about that does not exist files
# an error, burying the real failures.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_candidates.json" \
  IX_MOCK_LOCATE_EXIT=1
assert_empty "intercept/non-zero locate with candidates stays silent"

run_hook_with_debug_log ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_candidates.json" \
  IX_MOCK_LOCATE_EXIT=1
assert_log_contains "intercept/non-zero locate with a body is a miss, not a failure" \
  "MISS ix locate exited 1 with a body"

# An empty body with a non-zero exit is still a genuine failure and must not be
# swallowed by the same branch.
run_hook_with_debug_log ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE=/dev/null \
  IX_MOCK_LOCATE_EXIT=1
assert_log_not_contains "intercept/non-zero locate with no body stays a failure" \
  "MISS ix locate exited"

# Ix #853: exits 2, 3 and 4 with their records are a miss, exactly like exit 1.
# The ambiguous record from `locate` carries `code`, not `error`.
for _body in locate_ambiguous_target.json unresolved_target_suggestions.json workspace_not_mapped.json; do
  assert_like_exit_1 "intercept/locate ${_body%.json}" ix-intercept.sh "${FX_IN}/grep_plain.json" \
    IX_MOCK_LOCATE_EXIT 0 "MISS ix locate exited" IX_MOCK_LOCATE_FILE="${FX_IX}/${_body}"
done
# The ledger check is live: an empty body is still filed, whatever the code.
assert_like_exit_1 "intercept/locate with no body" ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_EXIT 1 "" IX_MOCK_LOCATE_FILE=/dev/null

# Glob → inventory → block when result set is manageable
run_hook ix-intercept.sh "${FX_IN}/glob_path.json"
assert_additional_context "intercept/glob pattern augments by default" "[ix inventory]"

run_hook ix-intercept.sh "${FX_IN}/glob_path.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_block_decision "intercept/glob pattern blocks when asked to" "Next: ix overview AuthService"

# Glob with absolute repo path → normalize before inventory so ix can resolve it
run_hook ix-intercept.sh "${FX_IN}/glob_path_absolute.json" \
  IX_MOCK_EXPECT_INVENTORY_PATH="myrepo" \
  IX_MOCK_EXPECT_INVENTORY_KIND="file" \
  IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_block_decision "intercept/glob absolute path normalized" "Next: ix overview AuthService"

# Ix #853 exit codes on `ix inventory`: a body is an answer, exactly as with
# exit 1 -- results still augment, an error record stays silent, neither files.
assert_like_exit_1 "intercept/inventory results" ix-intercept.sh "${FX_IN}/glob_path.json" \
  IX_MOCK_INVENTORY_EXIT 0 "MISS ix inventory exited"
assert_additional_context "intercept/inventory results with exit 4 still augment" "[ix inventory]"
for _body in ambiguous_target.json unresolved_target_suggestions.json workspace_not_mapped.json; do
  assert_like_exit_1 "intercept/inventory ${_body%.json}" ix-intercept.sh "${FX_IN}/glob_path.json" \
    IX_MOCK_INVENTORY_EXIT 0 "MISS ix inventory exited" IX_MOCK_INVENTORY_FILE="${FX_IX}/${_body}"
done
assert_like_exit_1 "intercept/inventory with no body" ix-intercept.sh "${FX_IN}/glob_path.json" \
  IX_MOCK_INVENTORY_EXIT 1 "" IX_MOCK_INVENTORY_FILE=/dev/null

# Empty / no-tool input → exit 0, no output
run_hook ix-intercept.sh "${_EMPTY_FIXTURE}"
assert_empty "intercept/no-tool input"

# Secret pattern → silently skipped (IX_SKIP_SECRET_PATTERNS default 1)
run_hook ix-intercept.sh "${_SECRET_FIXTURE}"
assert_empty "intercept/secret pattern suppressed"

# ix failure → graceful degradation → no output
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_MOCK_FAIL=1
assert_empty "intercept/ix failure degrades gracefully"

# A fuzzy resolution (a resolutionMode other than exact or preferred-kind) is not one
# definition the hook can stand behind: native Grep runs, nothing is injected,
# and the opt-in deny never fires on it.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_fuzzy.json"
assert_empty "intercept/fuzzy locate allows native Grep"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_fuzzy.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_empty "intercept/fuzzy locate is never denied"
# A looser scored pick is not one either.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_scored.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_empty "intercept/scored locate is never denied"
# The Grep hook gates the locate output once and hands the result on: a
# turned-down mode is logged once, and no `ix callers` runs for it.
run_hook_with_debug_log ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_scored.json"
_got=$(grep -c "LOCATE target not used: resolutionMode=scored" "${_IX_DEBUG_LOG}" 2>/dev/null)
if [ "$_got" = "1" ] && ! grep -q "CMD ix callers" "${_IX_DEBUG_LOG}"; then
  pass "intercept/scored locate is gated once, without ix callers"
else
  fail "intercept/scored locate is gated once, without ix callers" "log: $(cat "${_IX_DEBUG_LOG}" 2>/dev/null)"
fi
# preferred-kind is one target the CLI resolved itself (an exact-name tie broken
# by kind, or a near-exact score): injected, but never denied, because a
# near-exact score is not the name the user typed.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_preferred_kind.json"
assert_additional_context "intercept/preferred-kind locate augments" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; called from 4 places"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_preferred_kind.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_additional_context "intercept/preferred-kind locate augments, not denied, when the deny is on" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; called from 4 places"
# An explicit `exact` mode is denied like the missing mode (the default fixture).
_LOCATE_EXACT_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq '. + {resolutionMode: "exact"}' "${FX_IX}/locate_resolved.json" > "${_LOCATE_EXACT_FIXTURE}"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${_LOCATE_EXACT_FIXTURE}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_block_decision "intercept/exact-mode locate blocks when asked to" "Next: ix read AuthService | ix explain AuthService"
# If the CLI never prints a mode, a fuzzy pick (a different name) is neither
# injected nor denied; if it nests the mode in resolvedTarget, a nested fuzzy
# mode is read as fuzzy and a nested exact one as exact.
_LOCATE_FUZZY_UNLABELLED=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq 'del(.resolutionMode)' "${FX_IX}/locate_fuzzy.json" > "${_LOCATE_FUZZY_UNLABELLED}"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${_LOCATE_FUZZY_UNLABELLED}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_empty "intercept/fuzzy pick without a resolutionMode is never denied"
_LOCATE_FUZZY_NESTED=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq '.resolvedTarget.name = "AuthService" | .resolvedTarget.resolutionMode = .resolutionMode | del(.resolutionMode)' \
  "${FX_IX}/locate_fuzzy.json" > "${_LOCATE_FUZZY_NESTED}"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${_LOCATE_FUZZY_NESTED}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_empty "intercept/fuzzy mode nested in resolvedTarget is never denied"
_LOCATE_EXACT_NESTED=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq '.resolvedTarget.resolutionMode = "exact"' "${FX_IX}/locate_resolved.json" > "${_LOCATE_EXACT_NESTED}"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${_LOCATE_EXACT_NESTED}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_block_decision "intercept/exact mode nested in resolvedTarget blocks when asked to" "Next: ix read AuthService | ix explain AuthService"
# Nor does an ambiguous match deny the Grep, in either release's shape.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_candidates.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_empty "intercept/ambiguous locate (0.12.1 shape) is never denied"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_LOCATE_FILE="${FX_IX}/locate_ambiguous_target.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_empty "intercept/ambiguous locate is never denied"

# Escape hatch disables blocking even for exact high-confidence matches
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=0
assert_additional_context "intercept/block escape hatch augments" "is defined at src/auth.ts"

# What the Grep cannot say: callers at the call site, nearest the definition
# first, at most three named and the rest counted.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json"
assert_additional_context "intercept/callers at their call sites" \
  "src/app.ts:14 \`const auth = new AuthService(config);\`"
assert_additional_context "intercept/callers beyond three are counted" "(+1 more)"
if printf '%s' "${_OUT}" | grep -q "api/session.ts.*src/app.ts"; then
  fail "intercept/callers in the definition's directory lead" "got: ${_OUT}"
else
  pass "intercept/callers in the definition's directory lead"
fi
if printf '%s' "${_OUT}" | grep -qE "Prefer|ix text|text hits"; then
  fail "intercept/no grep hits repeated back, no ix nudge" "got: ${_OUT}"
else
  pass "intercept/no grep hits repeated back, no ix nudge"
fi

run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_MOCK_CALLERS_FILE="${FX_IX}/callers_none.json"
assert_additional_context "intercept/a definition nothing calls says so" "the graph has no callers for it"

# Only a callers result may say "no callers". Newer CLIs print an error record
# on stdout when `ix callers` fails (older ones printed nothing); read as a
# result it counted 0 callers and the hint said the graph had none. An error
# record, a record keyed `code`, a bare array, a total that is not a count and
# a plain-text error line all leave the definition on its own, as an empty
# stdout does, in both the Grep and the shell-grep hint.
_CALLERS_DIR=$(mktemp -d -p "${TEST_TMPDIR}")
_CALLERS_CODE_RECORD="${_CALLERS_DIR}/callers_code_record.json"
printf '%s\n' '{"code":"backend_unreachable","message":"offline","results":[],"summary":{"total":0}}' > "${_CALLERS_CODE_RECORD}"
_CALLERS_BARE_ARRAY="${_CALLERS_DIR}/callers_bare_array.json"
printf '%s\n' '[]' > "${_CALLERS_BARE_ARRAY}"
_CALLERS_BAD_TOTAL="${_CALLERS_DIR}/callers_bad_total.json"
printf '%s\n' '{"results":[],"summary":{"total":"none"}}' > "${_CALLERS_BAD_TOTAL}"
_CALLERS_LLM_LINE="${_CALLERS_DIR}/callers_llm_line.txt"
printf '%s\n' 'error code=backend_unreachable message="Ix backend not reachable at http://localhost:8090."' > "${_CALLERS_LLM_LINE}"
_callers_definition_only() {
  local _label="$1" _hook="$2" _input="$3" _want="$4"; shift 4
  run_hook "${_hook}" "${_input}" "$@"
  assert_additional_context "${_label}: definition kept" "${_want}"
  if printf '%s' "${_OUT}" | grep -qE "no callers|called from"; then
    fail "${_label}: no callers claim" "got: ${_OUT:0:200}"
  else
    pass "${_label}: no callers claim"
  fi
}
for _cal in "${FX_IX}/callers_error_backend.json" "${FX_IX}/callers_error_cli.json" \
    "${FX_IX}/ambiguous_target.json" "${FX_IX}/unresolved_target_suggestions.json" \
    "${FX_IX}/workspace_not_mapped.json" "${_CALLERS_CODE_RECORD}" "${_CALLERS_BARE_ARRAY}" \
    "${_CALLERS_BAD_TOTAL}" "${_CALLERS_LLM_LINE}"; do
  for _cal_exit in 1 0; do
    _callers_definition_only "intercept/callers $(basename "${_cal}") exit ${_cal_exit}" \
      ix-intercept.sh "${FX_IN}/grep_plain.json" "[ix] \`AuthService\` (class) is defined at src/auth.ts" \
      IX_MOCK_CALLERS_FILE="${_cal}" IX_MOCK_CALLERS_EXIT="${_cal_exit}"
  done
done
# The cases the error record must not change: an empty result still says so,
# and real callers are still listed, whatever the exit code.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_CALLERS_FILE="${FX_IX}/callers_none.json" IX_MOCK_CALLERS_EXIT=0
assert_additional_context "intercept/empty callers result says no callers" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; the graph has no callers for it"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_CALLERS_FILE="${FX_IX}/callers_results.json" IX_MOCK_CALLERS_EXIT=0
assert_additional_context "intercept/real callers are listed" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; called from 4 places"

# ix callers failing leaves the definition, which is still news to a Grep.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_CALLERS_FILE=/dev/null IX_MOCK_CALLERS_EXIT=1
assert_additional_context "intercept/callers failure keeps the definition" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts"

# Ix #853 exit codes on `ix callers`: the definition is reported exactly as
# with exit 1 and the same record, and callers never files an ix error.
assert_like_exit_1 "intercept/callers results" ix-intercept.sh "${FX_IN}/grep_plain.json" \
  IX_MOCK_CALLERS_EXIT 0 ""
for _body in ambiguous_target.json unresolved_target_suggestions.json workspace_not_mapped.json; do
  assert_like_exit_1 "intercept/callers ${_body%.json}" ix-intercept.sh "${FX_IN}/grep_plain.json" \
    IX_MOCK_CALLERS_EXIT 0 "" IX_MOCK_CALLERS_FILE="${FX_IX}/${_body}"
  assert_additional_context "intercept/callers ${_body%.json} with exit 4 keeps the definition" \
    "[ix] \`AuthService\` (class) is defined at src/auth.ts"
done

# Structured output format for block mode
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_HOOK_OUTPUT_STYLE=structured IX_BLOCK_ON_HIGH_CONFIDENCE=1
if [ "${_RC}" -ne 0 ]; then
  fail "intercept/structured block output mode" "expected exit 0, got ${_RC}"
elif [ -z "${_OUT}" ]; then
  fail "intercept/structured block output mode" "expected JSON output, got nothing"
elif ! echo "${_OUT}" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and .hookSpecificOutput.permissionDecision == "deny" and (.hookSpecificOutput.permissionDecisionReason | contains("Next: ix read AuthService"))' >/dev/null 2>&1; then
  fail "intercept/structured block output mode" "unexpected output: ${_OUT:0:180}"
else
  pass "intercept/structured block output mode"
fi

# ═════════════════════════════════════════════════════════════════════════════
# ix-pre-edit.sh — Edit and Write
#
# Fires on: PreToolUse(Edit), PreToolUse(Write), PreToolUse(MultiEdit)
# Fires when: target file is a code file AND riskLevel is medium/high/critical
#             AND effective dependents >= 3
#
# Correct input:  edit_high_risk.json (code file, high-risk fixture)
# No-op inputs:
#   - *.md, *.txt, *.lock, *.png, etc. → extension filter
#   - riskLevel=low → below warning threshold
#   - effective dependents < 3 → below noise threshold
#   - file not in graph (riskLevel=unknown) → skipped
#
# Expected stdout (when fires): JSON additionalContext starting with
#   "[ix] ⚠️  HIGH-RISK EDIT" or "[ix] ⚠️  CRITICAL EDIT" or "[ix] NOTE"
#
# Manual smoke test: see SMOKE_TESTS.md § ix-pre-edit.sh
# ═════════════════════════════════════════════════════════════════════════════
section "ix-pre-edit.sh"

# High-risk edit → warning injected
run_hook ix-pre-edit.sh "${FX_IN}/edit_high_risk.json"
assert_additional_context "pre-edit/high-risk edit warns"

run_hook_with_debug_log ix-pre-edit.sh "${FX_IN}/edit_high_risk.json"
assert_log_contains "pre-edit/debug logs impact command" "CMD ix impact src/auth.ts --format json"

# Low-risk edit → riskLevel=low → no output
run_hook ix-pre-edit.sh "${FX_IN}/edit_low_risk.json" \
  IX_MOCK_IMPACT_FILE="${FX_IX}/impact_low.json"
assert_empty "pre-edit/low-risk edit silent"

# Markdown file → skipped by extension filter → no output
run_hook ix-pre-edit.sh "${_EDIT_MD_FIXTURE}"
assert_empty "pre-edit/markdown file skipped"

# Write new file (no .md) → impact runs; high-risk fixture → warning injected
run_hook ix-pre-edit.sh "${FX_IN}/write_new_file.json"
assert_additional_context "pre-edit/write new file warns (high risk)"

# ix returns error → graceful degradation → no output
run_hook ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_MOCK_FAIL=1
assert_empty "pre-edit/ix failure degrades gracefully"

# Structured output format
run_hook ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_HOOK_OUTPUT_STYLE=structured
assert_structured "pre-edit/structured output mode"

# ── Non-zero exit WITH a body (Ix#547) ───────────────────────────────────────
#
# `ix impact` on the file being edited is the most frequent ix call this plugin
# makes, and Ix#547 makes it exit 1 for a target it cannot resolve -- while
# still printing the record. A miss there is routine: a new file, or one not
# yet ingested. The hook must read that record rather than bailing on the exit
# code, and must not file it as an ix error.
#
# Distinguished from IX_MOCK_FAIL above, which suppresses stdout as well: the
# whole point here is a failing exit code *with* usable output.

# High-risk body, non-zero exit → the body still drives the warning.
run_hook ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_MOCK_IMPACT_EXIT=1
assert_additional_context "pre-edit/non-zero exit with a body still warns"

# Unresolved-target record, non-zero exit → no riskLevel, so the hook exits
# quietly on the existing "not in graph" branch rather than reporting a failure.
run_hook ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" \
  IX_MOCK_IMPACT_EXIT=1 IX_MOCK_IMPACT_FILE="${FX_IX}/unresolved_target.json"
assert_empty "pre-edit/unresolved target is silent, not an error"

run_hook_with_debug_log ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_MOCK_IMPACT_EXIT=1
assert_log_contains "pre-edit/logs a miss rather than a failure" "MISS ix impact exited 1 with a body"

# Ix #853 exit codes on `ix impact`: exactly as exit 1 with the same body -- a
# high-risk record still warns, an error record is silent, neither files.
assert_like_exit_1 "pre-edit/impact results" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" \
  IX_MOCK_IMPACT_EXIT 0 "MISS ix impact exited"
assert_additional_context "pre-edit/impact results with exit 4 still warn"
for _body in ambiguous_target.json unresolved_target_suggestions.json workspace_not_mapped.json; do
  assert_like_exit_1 "pre-edit/impact ${_body%.json}" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" \
    IX_MOCK_IMPACT_EXIT 0 "MISS ix impact exited" IX_MOCK_IMPACT_FILE="${FX_IX}/${_body}"
  assert_empty "pre-edit/impact ${_body%.json} with exit 4 is silent"
done
assert_like_exit_1 "pre-edit/impact with no body" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" \
  IX_MOCK_IMPACT_EXIT 1 "" IX_MOCK_IMPACT_FILE=/dev/null

# ═════════════════════════════════════════════════════════════════════════════
# ix-bash.sh — Bash grep intercept
#
# Fires on: PreToolUse(Bash)
# Fires when: command contains grep or rg with an extractable pattern
#
# Correct inputs (all four command forms fire the hook):
#   - Direct:    grep -r 'AuthService' src/
#   - cd&&rg:    cd src && rg AuthService
#   - Subshell:  (cd src; grep -r 'AuthService' .)
#   - Pipeline:  find src -name '*.ts' | xargs grep AuthService
#
# No-op inputs:
#   - Non-grep commands (ls, cat, git, etc.) → not a search command
#   - Patterns that look like secrets/tokens → IX_SKIP_SECRET_PATTERNS guard
#   - Pattern too short (< 3 chars)
#
# Visible output: stdout JSON with additionalContext (no stderr line emitted)
# Manual smoke test: see SMOKE_TESTS.md § ix-bash.sh
# ═════════════════════════════════════════════════════════════════════════════
section "ix-bash.sh"

# bash grep command → locate + callers → additionalContext
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}"
assert_additional_context "bash/grep intercepted"
assert_additional_context "bash/grep answered with definition and callers" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; called from 4 places"
if printf '%s' "${_OUT}" | grep -qE "Prefer|text hits"; then
  fail "bash/no grep hits repeated back, no ix nudge" "got: ${_OUT}"
else
  pass "bash/no grep hits repeated back, no ix nudge"
fi

# Candidates but no one definition → the shell grep answers alone.
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_MOCK_LOCATE_FILE="${FX_IX}/locate_candidates.json"
assert_empty "bash/candidates without one definition stay silent"

# A fuzzy resolution is not worth a line.
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_MOCK_LOCATE_FILE="${FX_IX}/locate_fuzzy.json"
assert_empty "bash/fuzzy resolution stays silent"
# Nor is a fuzzy pick the CLI prints without a mode: its name is not the one
# grepped for, so ix_locate_confident turns it down.
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_MOCK_LOCATE_FILE="${_LOCATE_FUZZY_UNLABELLED}"
assert_empty "bash/fuzzy pick without a resolutionMode stays silent"
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_MOCK_LOCATE_FILE="${FX_IX}/locate_scored.json"
assert_empty "bash/scored resolution stays silent"
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_MOCK_LOCATE_FILE="${FX_IX}/locate_preferred_kind.json"
assert_additional_context "bash/preferred-kind resolution answered with definition and callers" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; called from 4 places"

# The shell-grep hint reads callers the same way: an error record on stdout is
# not "no callers" (see the intercept cases above).
for _cal in "${FX_IX}/callers_error_backend.json" "${FX_IX}/callers_error_cli.json" "${_CALLERS_LLM_LINE}"; do
  _callers_definition_only "bash/callers $(basename "${_cal}")" ix-bash.sh "${_BASH_GREP_FIXTURE}" \
    "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20" \
    IX_MOCK_CALLERS_FILE="${_cal}" IX_MOCK_CALLERS_EXIT=1
done
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_MOCK_CALLERS_FILE="${FX_IX}/callers_none.json"
assert_additional_context "bash/empty callers result says no callers" \
  "[ix] \`AuthService\` (class) is defined at src/auth.ts:3-20; the graph has no callers for it"

# An alternation is a grep expression, not a symbol: nothing in the graph is
# named `a|b`, so the two ix calls could only come back empty. It must be
# skipped for THAT reason and not as a suspected secret -- the long snake_case
# token still has to pass the secret detector (see the lib-level case above).
run_hook ix-bash.sh "${_BASH_RG_ALT_FIXTURE}"
assert_empty "bash/rg alternation skipped as literal"

run_hook_with_debug_log ix-bash.sh "${_BASH_RG_ALT_FIXTURE}"
assert_log_contains "bash/rg alternation skipped for intent, not as a secret" "SKIP literal intent"
assert_log_not_contains "bash/rg alternation is not read as a secret" "SKIP looks like secret"

# wrapped cd && rg command should still be intercepted
run_hook ix-bash.sh "${_BASH_CD_RG_FIXTURE}"
assert_additional_context "bash/cd and rg intercepted" "AuthService"

# subshell-wrapped grep command should still be intercepted
run_hook ix-bash.sh "${_BASH_SUBSHELL_GREP_FIXTURE}"
assert_additional_context "bash/subshell grep intercepted" "AuthService"

# pipeline-prefixed xargs grep should still be intercepted
run_hook ix-bash.sh "${_BASH_PIPELINE_GREP_FIXTURE}"
assert_additional_context "bash/pipeline grep intercepted" "AuthService"

# Non-grep command (ls) → not intercepted → no output
run_hook ix-bash.sh "${_BASH_LS_FIXTURE}"
assert_empty "bash/non-grep command skipped"

# No-tool input → exit 0, no output
run_hook ix-bash.sh "${_EMPTY_FIXTURE}"
assert_empty "bash/no-tool input"

# Secret pattern in grep → silently skipped
run_hook ix-bash.sh "${_SECRET_BASH_FIXTURE}"
assert_empty "bash/secret pattern suppressed"

# ix returns error → graceful degradation → no output
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_MOCK_FAIL=1
assert_empty "bash/ix failure degrades gracefully"

# Ix #853 exit codes on `ix locate`: a record is a miss, exactly like exit 1;
# only an empty body is filed.
for _body in locate_ambiguous_target.json unresolved_target_suggestions.json workspace_not_mapped.json; do
  assert_like_exit_1 "bash/locate ${_body%.json}" ix-bash.sh "${_BASH_GREP_FIXTURE}" \
    IX_MOCK_LOCATE_EXIT 0 "MISS ix locate exited" IX_MOCK_LOCATE_FILE="${FX_IX}/${_body}"
  assert_empty "bash/locate ${_body%.json} with exit 4 is silent"
done
assert_like_exit_1 "bash/locate with no body" ix-bash.sh "${_BASH_GREP_FIXTURE}" \
  IX_MOCK_LOCATE_EXIT 1 "" IX_MOCK_LOCATE_FILE=/dev/null

# Structured output format
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_HOOK_OUTPUT_STYLE=structured
assert_structured "bash/structured output mode"

# ═════════════════════════════════════════════════════════════════════════════
# ix-dependents.sh — what depends on the code an edit changed
#
# Fires on: PostToolUse(Edit|MultiEdit|Write|Bash)
# Hands the hook input to `ix hook claude-post-edit` and passes on what it says.
# ═════════════════════════════════════════════════════════════════════════════
section "ix-dependents.sh"

_DEP_BASH_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"s-dep","hook_event_name":"PostToolUse","cwd":"/repo","tool_name":"Bash","tool_input":{"command":"python3 - <<EOF\\n...\\nEOF"},"tool_response":{"stdout":""}}' \
  > "${_DEP_BASH_FIXTURE}"
_DEP_STDIN_LOG=$(mktemp -p "${TEST_TMPDIR}")

run_hook ix-dependents.sh "${_DEP_BASH_FIXTURE}" IX_MOCK_HOOK_STDIN_LOG="${_DEP_STDIN_LOG}"
assert_additional_context "dependents/an edit through Bash reports its callers" "Ix: you changed \`login\`"
if grep -q '"tool_name":"Bash"' "${_DEP_STDIN_LOG}" && grep -q '"session_id":"s-dep"' "${_DEP_STDIN_LOG}"; then
  pass "dependents/the hook input reaches ix hook unchanged"
else
  fail "dependents/the hook input reaches ix hook unchanged" "got: $(cat "${_DEP_STDIN_LOG}")"
fi

run_hook ix-dependents.sh "${FX_IN}/edit_high_risk.json"
assert_additional_context "dependents/an Edit reports its callers" "These may need updating"

run_hook ix-dependents.sh "${_DEP_BASH_FIXTURE}" IX_MOCK_HOOK_FILE=/dev/null
assert_empty "dependents/nothing to report prints nothing"

run_hook ix-dependents.sh "${_DEP_BASH_FIXTURE}" IX_MOCK_NO_HOOK=1
assert_empty "dependents/an ix without \`ix hook\` prints nothing"

run_hook ix-dependents.sh "${_DEP_BASH_FIXTURE}" IX_MOCK_FAIL=1
assert_empty "dependents/ix failure degrades gracefully"

run_hook ix-dependents.sh "${_DEP_BASH_FIXTURE}" IX_EDIT_DEPENDENTS=off
assert_empty "dependents/IX_EDIT_DEPENDENTS=off"

run_hook ix-dependents.sh "${_EMPTY_FIXTURE}"
assert_empty "dependents/no-tool input"

# ── Read-only Bash commands skip `ix hook` (hooks/lib/bash-write.sh) ─────────
# The report is diff-based, so after `cat` or `git diff` there is nothing new;
# the next command that may write catches up. After a report the next command
# runs the hook once even if it only reads: ix carries the symbols it capped
# to its next run.

# _dep_fixture <session> <tool> <command>  → path of a PostToolUse payload
_dep_fixture() {
  local _f; _f=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
  jq -cn --arg sid "$1" --arg tool "$2" --arg cmd "$3" \
    '{session_id: $sid, hook_event_name: "PostToolUse", cwd: "/repo", tool_name: $tool,
      tool_input: (if $tool == "Bash" then {command: $cmd} else {file_path: "/repo/src/auth.ts"} end)}' > "${_f}"
  printf '%s' "${_f}"
}

# dep_run <name> <want: hook|skip> <fixture> <state dir> [KEY=VAL ...]
# Runs ix-dependents.sh with a TMPDIR that persists across calls (the plugin's
# state lives there) and checks whether it asked `ix hook`.
dep_run() {
  local _name="$1" _want="$2" _fx="$3" _state="$4"; shift 4
  local _calls="${_state}/calls.log" _asked=skip
  : > "${_calls}"
  run_hook ix-dependents.sh "${_fx}" TMPDIR="${_state}" IX_MOCK_CALL_LOG="${_calls}" "$@"
  grep -q '^hook claude-post-edit' "${_calls}" && _asked=hook
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"
  elif [ "${_asked}" != "${_want}" ]; then
    fail "${_name}" "expected ${_want}, got ${_asked} (ix calls: $(tr '\n' ';' < "${_calls}"))"
  elif [ "${_want}" = "skip" ] && [ -n "${_OUT}" ]; then
    fail "${_name}" "a skipped run printed: ${_OUT:0:100}"
  else
    pass "${_name}"
  fi
}

_DEP_GIT_DIFF=$(_dep_fixture s-ro Bash "git diff")
_DEP_CAT_HEAD=$(_dep_fixture s-ro Bash "cat src/auth.ts | head -20")
_DEP_SED_I=$(_dep_fixture s-ro Bash "sed -i 's/a/b/' src/auth.ts")
_DEP_EDIT=$(_dep_fixture s-ro Edit "")
_DEP_OTHER_SESSION=$(_dep_fixture s-other Bash "git status")

_dep_state=$(mktemp -d -p "${TEST_TMPDIR}")
dep_run "dependents/read-only: git diff skips ix hook" skip "${_DEP_GIT_DIFF}" "${_dep_state}"
dep_run "dependents/read-only: a cat | head pipeline skips ix hook" skip "${_DEP_CAT_HEAD}" "${_dep_state}"
dep_run "dependents/read-only: sed -i asks ix hook" hook "${_DEP_SED_I}" "${_dep_state}"
assert_additional_context "dependents/read-only: sed -i still reports" "Ix: you changed \`login\`"
dep_run "dependents/read-only: another session is not owed a follow-up" skip "${_DEP_OTHER_SESSION}" "${_dep_state}"
# The follow-up: the hook runs once more, and passes on what ix says then.
dep_run "dependents/read-only: the command after a report asks ix hook" hook "${_DEP_GIT_DIFF}" "${_dep_state}"
assert_additional_context "dependents/read-only: the follow-up passes on ix's report" "Ix: you changed \`login\`"
# That follow-up reported too, so one more is owed; this one finds nothing.
dep_run "dependents/read-only: a report is followed up again" hook "${_DEP_GIT_DIFF}" "${_dep_state}" \
  IX_MOCK_HOOK_FILE=/dev/null
assert_empty "dependents/read-only: an empty follow-up prints nothing"
dep_run "dependents/read-only: after a silent run, reads skip again" skip "${_DEP_GIT_DIFF}" "${_dep_state}"

# A report prunes markers sessions left behind a day ago, and only those.
_dep_state=$(mktemp -d -p "${TEST_TMPDIR}")
_dep_cache="${_dep_state}/ix-plugin-cache-${UID}"
mkdir -p "${_dep_cache}" && chmod 700 "${_dep_cache}"
: > "${_dep_cache}/dependents-owed-stale"
touch -d '2 days ago' "${_dep_cache}/dependents-owed-stale"
: > "${_dep_cache}/dependents-owed-recent"
dep_run "dependents/markers: a report runs ix hook" hook "${_DEP_SED_I}" "${_dep_state}"
if [ ! -e "${_dep_cache}/dependents-owed-stale" ] && [ -e "${_dep_cache}/dependents-owed-recent" ] \
   && [ -e "${_dep_cache}/dependents-owed-s-ro" ]; then
  pass "dependents/markers: a day-old marker is pruned, recent ones kept"
else
  fail "dependents/markers: a day-old marker is pruned, recent ones kept" "left: $(ls "${_dep_cache}" | tr '\n' ' ')"
fi

_dep_state=$(mktemp -d -p "${TEST_TMPDIR}")
dep_run "dependents/read-only: an Edit always asks ix hook" hook "${_DEP_EDIT}" "${_dep_state}"
dep_run "dependents/read-only: a read after an Edit's report is a follow-up" hook "${_DEP_CAT_HEAD}" "${_dep_state}" \
  IX_MOCK_HOOK_FILE=/dev/null
dep_run "dependents/read-only: ...and only one" skip "${_DEP_CAT_HEAD}" "${_dep_state}"

_dep_state=$(mktemp -d -p "${TEST_TMPDIR}")
dep_run "dependents/IX_BASH_EDIT_CLASSIFIER=off asks ix hook after git diff" hook "${_DEP_GIT_DIFF}" "${_dep_state}" \
  IX_BASH_EDIT_CLASSIFIER=off
run_hook ix-dependents.sh "${_DEP_GIT_DIFF}" IX_BASH_EDIT_CLASSIFIER=off
assert_additional_context "dependents/IX_BASH_EDIT_CLASSIFIER=off reports as before" "Ix: you changed \`login\`"

# ═════════════════════════════════════════════════════════════════════════════
# Off by default: ix-bash.sh, ix-intercept.sh, ix-pre-edit.sh, ix-dependents.sh
#
# With no switch set, each one exits on its first lines: no ix call, no jq, no
# library (which would create the plugin's state dir), no output, exit 0.
# ═════════════════════════════════════════════════════════════════════════════
section "off by default"

# A jq that logs itself, first on PATH, so a call shows up in the call log.
_OFF_BIN=$(mktemp -d -p "${TEST_TMPDIR}")
_REAL_JQ=$(command -v jq)
printf '#!/usr/bin/env bash\nprintf "jq %%s\\n" "$*" >> "${IX_MOCK_CALL_LOG:-/dev/null}"\nexec "%s" "$@"\n' \
  "${_REAL_JQ}" > "${_OFF_BIN}/jq"
chmod +x "${_OFF_BIN}/jq"

# off_case <name> <hook.sh> <fixture> [KEY=VAL ...]
off_case() {
  local _name="$1" _hook="$2" _fx="$3"; shift 3
  local _state; _state=$(mktemp -d -p "${TEST_TMPDIR}")
  PATH="${_OFF_BIN}:${PATH}" run_hook "${_hook}" "${_fx}" \
    TMPDIR="${_state}" IX_MOCK_CALL_LOG="${_state}/calls.log" "$@"
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"
  elif [ -n "${_OUT}" ]; then
    fail "${_name}" "expected no output, got: ${_OUT:0:100}"
  elif [ -s "${_state}/calls.log" ]; then
    fail "${_name}" "expected no ix or jq call, got: $(tr '\n' ';' < "${_state}/calls.log")"
  elif compgen -G "${_state}/ix-plugin-cache-*" >/dev/null; then
    fail "${_name}" "the hook library was sourced (state dir created)"
  else
    pass "${_name}"
  fi
}

_switches_default
off_case "off/ix-bash.sh: shell grep" ix-bash.sh "${_BASH_GREP_FIXTURE}"
off_case "off/ix-bash.sh: rg alternation" ix-bash.sh "${_BASH_RG_ALT_FIXTURE}"
off_case "off/ix-bash.sh: not a search" ix-bash.sh "${_BASH_LS_FIXTURE}"
off_case "off/ix-intercept.sh: Grep" ix-intercept.sh "${FX_IN}/grep_plain.json"
off_case "off/ix-intercept.sh: Grep with block explicitly off" ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=0
off_case "off/ix-intercept.sh: Glob inventory" ix-intercept.sh "${FX_IN}/glob_path.json"
off_case "off/ix-pre-edit.sh: high-risk Edit" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json"
off_case "off/ix-pre-edit.sh: Write" ix-pre-edit.sh "${FX_IN}/write_new_file.json"
off_case "off/ix-dependents.sh: edit through Bash" ix-dependents.sh "${_DEP_BASH_FIXTURE}"
off_case "off/ix-dependents.sh: Edit" ix-dependents.sh "${FX_IN}/edit_high_risk.json"
off_case "off/ix-dependents.sh: read-only Bash" ix-dependents.sh "${_DEP_GIT_DIFF}"
# Only `on` turns a hook on; an explicit off (the old IX_EDIT_DEPENDENTS=off) stays off.
off_case "off/IX_GREP_INTERCEPT=off: ix-bash.sh" ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_GREP_INTERCEPT=off
off_case "off/IX_GREP_INTERCEPT=off: ix-intercept.sh" ix-intercept.sh "${FX_IN}/grep_plain.json" IX_GREP_INTERCEPT=off
off_case "off/IX_PRE_EDIT_GATE=off" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_PRE_EDIT_GATE=off
off_case "off/IX_EDIT_DEPENDENTS=off" ix-dependents.sh "${_DEP_BASH_FIXTURE}" IX_EDIT_DEPENDENTS=off
# Each switch turns on its own hooks only.
off_case "off/IX_EDIT_DEPENDENTS=on leaves ix-pre-edit.sh off" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_EDIT_DEPENDENTS=on
off_case "off/IX_PRE_EDIT_GATE=on leaves ix-dependents.sh off" ix-dependents.sh "${FX_IN}/edit_high_risk.json" IX_PRE_EDIT_GATE=on
off_case "off/IX_PRE_EDIT_GATE=on leaves ix-intercept.sh off" ix-intercept.sh "${FX_IN}/grep_plain.json" IX_PRE_EDIT_GATE=on

# One switch on restores that hook as it was (the sections above run them all on).
run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_GREP_INTERCEPT=on
assert_additional_context "off/IX_GREP_INTERCEPT=on: ix-bash.sh speaks" "is defined at src/auth.ts"
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_GREP_INTERCEPT=on
assert_additional_context "off/IX_GREP_INTERCEPT=on: ix-intercept.sh speaks" "is defined at src/auth.ts"
# IX_BLOCK_ON_HIGH_CONFIDENCE=1 alone still blocks, as it did before the switch.
run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_block_decision "off/IX_BLOCK_ON_HIGH_CONFIDENCE=1 alone: Grep still blocked"
run_hook ix-intercept.sh "${FX_IN}/glob_path.json" IX_BLOCK_ON_HIGH_CONFIDENCE=1
assert_block_decision "off/IX_BLOCK_ON_HIGH_CONFIDENCE=1 alone: Glob still blocked"
off_case "off/IX_BLOCK_ON_HIGH_CONFIDENCE=1 leaves ix-bash.sh off" ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
run_hook ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_PRE_EDIT_GATE=on
assert_additional_context "off/IX_PRE_EDIT_GATE=on: ix-pre-edit.sh speaks" "HIGH-RISK EDIT"
run_hook ix-dependents.sh "${_DEP_BASH_FIXTURE}" IX_EDIT_DEPENDENTS=on
assert_additional_context "off/IX_EDIT_DEPENDENTS=on: ix-dependents.sh speaks" "Ix: you changed \`login\`"
_switches_on

# ═════════════════════════════════════════════════════════════════════════════
# ix_bash_may_write — which Bash command lines can only read
# (hooks/lib/bash-write.sh; returns 1 for "reads", 0 for "may write")
# ═════════════════════════════════════════════════════════════════════════════
section "ix_bash_may_write"

# bw_case <reads|writes> <command>
bw_case() {
  local _want="$1" _cmd="$2" _got
  _got=$(bash -c 'source "$1/lib/bash-write.sh"; if ix_bash_may_write "$2"; then echo writes; else echo reads; fi' \
    _ "${HOOKS_DIR}" "${_cmd}" 2>&1)
  if [ "${_got}" = "${_want}" ]; then
    pass "classify/${_want}: ${_cmd//$'\n'/\\n}"
  else
    fail "classify/${_want}: ${_cmd//$'\n'/\\n}" "got ${_got}"
  fi
}

# Read-only commands, alone and combined.
bw_case reads 'cat src/a.ts'
bw_case reads 'ls -la src/'
bw_case reads 'head -n 20 a.ts && tail -5 b.ts'
bw_case reads 'wc -l a b; pwd; which ix'
bw_case reads "echo 'x' | tr a b | sort | uniq -c"
bw_case reads 'jq -r .name package.json'
bw_case reads '[ -f x ] && echo yes || echo no'
bw_case reads 'test -d src'
bw_case reads 'ls src/ &'
bw_case reads 'cd src && rg AuthService'
bw_case reads '(cd src; grep -r AuthService .)'
bw_case reads $'grep foo \\\n  src'
bw_case reads $'ls\ncat a.txt'
bw_case reads 'diff a.ts b.ts'
bw_case reads 'stat -c %s a.ts'
# Quoted text is data.
bw_case reads 'grep -E "a|b" src/x.ts'
bw_case reads "rg -n 'foo|bar; rm -rf /' hooks"
bw_case reads 'echo "a > b && rm -rf /"'
bw_case reads "cat 'file > name'"
bw_case reads 'echo a\>b'
bw_case reads 'grep "" file'
# Redirects that write nothing.
bw_case reads 'grep foo src 2>/dev/null'
bw_case reads 'ls >/dev/null 2>&1'
bw_case reads 'ls > /dev/null'
bw_case reads 'ls 2>&1 >/dev/null'
bw_case reads 'cat x 2>&1 | head -5'
bw_case reads 'ls &>/dev/null'
bw_case reads 'echo oops >&2'
bw_case reads 'cat < input.txt'
# Env assignments and wrappers.
bw_case reads 'FOO=1 BAR=2 grep x y'
bw_case reads 'time rg foo'
bw_case reads 'nice -n 5 grep x .'
bw_case reads 'command ls'
bw_case reads "find . -name '*.ts' | xargs grep -l foo"
bw_case reads 'find . -print0 | xargs -0 -n 1 wc -l'
bw_case reads '! grep -q foo a.ts'
bw_case reads '{ ls; cat a; }'
# find, sed, awk without their write flags.
bw_case reads "find src -type f -name '*.js'"
bw_case reads 'fd -e ts auth'
bw_case reads "sed -n '1,20p' a.ts"
bw_case reads "sed -E 's/a/b/' a.ts"
bw_case reads "awk '{print \$1}' a.txt"
bw_case reads 'sort -u -k2 a.txt'
# git, read-only subcommands.
bw_case reads 'git status'
bw_case reads 'git diff HEAD~1 -- src'
bw_case reads 'git log --oneline -5'
bw_case reads 'git show HEAD:src/a.ts'
bw_case reads 'git blame -L 1,20 a.ts'
bw_case reads 'git -C sub status --short'
bw_case reads 'git --no-pager log -p'
bw_case reads 'git -c color.ui=never diff'
bw_case reads 'git ls-files | grep auth'
bw_case reads 'git rev-parse --show-toplevel'
bw_case reads 'git branch'
bw_case reads 'git remote -v'

# Unknown commands.
bw_case writes ''
bw_case writes 'npm test'
bw_case writes 'make'
bw_case writes 'rm -rf build'
bw_case writes 'cd src && make'
bw_case writes 'true && rm x'
bw_case writes 'echo hi | python3 script.py'
bw_case writes 'cat x | sh'
bw_case writes 'bash -c "cat x"'
bw_case writes 'env FOO=1 grep x'
bw_case writes '$EDITOR file'
bw_case writes 'if true; then ls; fi'
bw_case writes 'ls | tee out.txt'
bw_case writes 'xargs rm'
bw_case writes 'find . | xargs -I {} cp {} /tmp'
bw_case writes 'time make'
bw_case writes './grep foo'
# Redirects to a file.
bw_case writes 'echo hi > out.txt'
bw_case writes 'echo hi >> out.txt'
bw_case writes 'echo hi>out.txt'
bw_case writes 'cat a 2> err.log'
bw_case writes 'ls &> out.log'
bw_case writes 'ls >| out'
bw_case writes 'ls >&out.log'
bw_case writes 'grep -E "a|b" x > out'
bw_case writes 'ls >/dev/null; echo x > y'
bw_case writes 'ls <> file'
# Heredocs and herestrings.
bw_case writes $'cat <<EOF > x.ts\nexport const a = 1;\nEOF'
bw_case writes $'python3 - <<\'EOF\'\nprint(1)\nEOF'
bw_case writes $'cat <<EOF\nhello\nEOF'
bw_case writes 'grep x <<< "$v"'
# Substitutions run commands, even inside double quotes.
bw_case writes 'echo "$(touch f)"'
bw_case writes 'echo `touch f`'
bw_case writes 'cat $(ls)'
bw_case writes 'diff <(git show HEAD:a) a'
bw_case writes 'ls > >(tee out)'
bw_case writes "echo 'unterminated"
# In-place and exec flags.
bw_case writes "sed -i 's/a/b/' x.ts"
bw_case writes "sed -i.bak 's/a/b/' x.ts"
bw_case writes "sed --in-place=.bak 's/a/b/' x.ts"
bw_case writes "sed -Ei 's/a/b/' x.ts"
bw_case writes "find . -name '*.pyc' -delete"
bw_case writes 'find . -name x -exec rm {} \;'
bw_case writes 'find . -execdir touch {} +'
bw_case writes 'find . -ok rm {} \;'
bw_case writes 'find . -fprint out'
bw_case writes 'find . -fls out'
bw_case writes 'fd -e pyc -x rm'
bw_case writes "awk -i inplace '{print}' f"
bw_case writes 'sort -o out.txt in.txt'
bw_case writes 'tree -o out.txt'
# Output operands, and scripts or flags that write or run a program.
bw_case writes 'uniq in.txt out.txt'
bw_case writes 'xxd in out'
bw_case writes 'xxd -r dump.hex out.bin'
bw_case writes 'less -o log f'
bw_case writes 'less --log-file=log f'
bw_case writes 'file -C -m magic'
bw_case writes "awk '{print > \"out\"}' f"
bw_case writes "awk '{print | \"sh\"}' f"
bw_case writes "awk 'BEGIN{system(\"rm x\")}'"
bw_case writes 'awk -f prog.awk f'
bw_case writes "sed -n 'w out' f"
bw_case writes "sed 's/a/b/w out' f"
bw_case writes "sed '1e date' f"
bw_case writes 'sed -f script.sed f'
bw_case writes "rg --pre 'sh' foo"
bw_case writes 'rg --pre=./conv foo'
bw_case writes 'git diff --output=x'
bw_case writes 'git log -p --ext-diff'
bw_case writes 'git grep -Ovim foo'
bw_case writes "sed -n 's/a/b/gw out' f"
bw_case writes "sed 's/a/b/e' f"
bw_case writes 'awk -fprog.awk f'
bw_case writes 'tree -oout.txt'
bw_case writes 'git -c diff.external=./w.sh diff'
bw_case writes 'git -c core.pager=./p.sh log'
bw_case writes 'git -c alias.st=!rm status'
bw_case writes 'git --exec-path=. diff'
bw_case reads "sed -n '/^def /p' f"
bw_case reads 'awk -F, "{print \$2}" f'
bw_case reads 'git -c core.quotepath=off status'
bw_case reads 'uniq -c in.txt'
bw_case reads 'xxd f'
bw_case reads 'less f'
bw_case reads 'file a.bin'
bw_case reads "sed -E 's/hello world/the end/' a"
bw_case reads 'rg -n --type ts foo'
bw_case reads 'git diff --stat HEAD'
# Rarer write forms: other sed delimiters, `-` as input, combined fd flags, ag's pager.
bw_case writes "sed 's#a#b#gw out' f"
bw_case writes "sed 's|a|b|e' f"
bw_case writes 'xxd -r - out'
bw_case writes 'uniq - out'
bw_case writes 'fd -Hx rm'
bw_case writes 'fd -HX rm'
bw_case writes 'ag --pager rm x'
bw_case writes 'ag --pager=./p x'
bw_case reads "sed 's#a#b#g' f"
bw_case reads 'uniq -'
bw_case reads 'cat f | xxd -'
bw_case reads 'fd -H --exclude node_modules auth'
bw_case reads 'ag -l foo src'
# Leading assignments that pick the program that runs.
bw_case writes 'GIT_EXTERNAL_DIFF=./w.sh git diff'
bw_case writes "GIT_PAGER='sh -c rm' git log"
bw_case writes 'PAGER=./x git log'
bw_case writes "LESSOPEN='|rm x' less f"
bw_case writes 'PATH=.:$PATH cat f'
bw_case writes 'RIPGREP_CONFIG_PATH=./rc rg foo'
bw_case writes 'FOO=1 LD_PRELOAD=./x.so cat f'
bw_case reads 'GIT_PAGER=cat git log'
bw_case reads 'PAGER= git log'
bw_case reads 'LANG=C grep x f'
# Comments: a quote in one does not open a string, and `#` inside a word is text.
bw_case writes $'cat f # isn\'t\nsed -i s/a/b/ f # it\'s'
bw_case writes $'ls # it\'s\necho hi > out'
bw_case reads $'cat f # isn\'t\ngrep x f # it\'s'
bw_case reads 'grep x f # > out.txt'
bw_case reads '# just a comment'
bw_case reads 'echo a#b'
bw_case writes 'echo a#b > out'
# git, everything else.
bw_case writes 'git commit -m "x"'
bw_case writes 'git checkout -- a.ts'
bw_case writes 'git stash'
bw_case writes 'git branch -D x'
bw_case writes 'git remote add o url'
bw_case writes 'git apply p.diff'
bw_case writes 'git'
bw_case writes 'git status && git commit -am wip'
# Multibyte text is data too; long lines up to the cap are parsed.
bw_case reads 'grep -n "héllo|wörld → ok" src'
bw_case writes 'echo "→" > out.txt'
bw_case reads "cat $(printf 'src/f%03d.ts ' {1..70})"
# Over the length cap: not parsed, so not trusted.
bw_case writes "cat $(printf 'a%.0s' {1..1030})"

# ═════════════════════════════════════════════════════════════════════════════
# ix-briefing.sh — starting points for the task on a session's first prompt
# ═════════════════════════════════════════════════════════════════════════════
section "ix-briefing.sh starting points"

_START_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"s-start","prompt":"AuthService.login rejects valid tokens after the session refresh; fix it so refreshed sessions can log in"}' \
  > "${_START_FIXTURE}"
_START_STATE=$(mktemp -d -p "${TEST_TMPDIR}")
_START_STDIN_LOG=$(mktemp -p "${TEST_TMPDIR}")

# run_hook gives each run its own TMPDIR, and with it a fresh state dir; the
# once-per-session cases share one instead.
run_start_hook() {
  _RC=0
  _OUT=$(env TMPDIR="${_START_STATE}" IX_HEALTH_CACHE="${_START_STATE}/ix-healthy" \
    IX_LEDGER_MODE="off" IX_ERROR_MODE="off" "$@" PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-briefing.sh" < "${_START_FIXTURE}" 2>/dev/null) || _RC=$?
  _HOOK_EVENT="UserPromptSubmit"
  check_host_schema "ix-briefing.sh start points${*:+ $*}"
}

run_start_hook IX_MOCK_CONTEXT_STDIN_LOG="${_START_STDIN_LOG}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
assert_additional_context "start/first prompt gets Ix's starting points" "[ix] Starting points for this task"
assert_additional_context "start/the lean bundle is passed on" "src/auth.ts  AuthService  the issue names it"
if grep -q "AuthService.login rejects valid tokens" "${_START_STDIN_LOG}"; then
  pass "start/the prompt reaches ix on stdin"
else
  fail "start/the prompt reaches ix on stdin" "got: $(cat "${_START_STDIN_LOG}")"
fi

run_start_hook IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
if printf '%s' "${_OUT}" | grep -q "Starting points"; then
  fail "start/only the session's first prompt" "got: ${_OUT}"
else
  pass "start/only the session's first prompt"
fi

run_hook_with_debug_log ix-briefing.sh "${_START_FIXTURE}" IX_MOCK_CONTEXT_FILE="${FX_IX}/context_lean_none.txt" \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
if printf '%s' "${_OUT}" | grep -q "Starting points\|no confident starting point"; then
  fail "start/no line when Ix trusts no starting point" "got: ${_OUT}"
else
  pass "start/no line when Ix trusts no starting point"
fi
# The debug log keeps Ix's reason, not just the verdict.
assert_log_contains "start/the trusts-none log line carries Ix's reason" \
  "SKIP start points (Ix trusts none): Ix found no confident starting point for this issue: nothing in the issue resolved to a definition."


run_hook ix-briefing.sh "${_START_FIXTURE}" IX_ISSUE_START=off IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
if printf '%s' "${_OUT}" | grep -q "Starting points"; then
  fail "start/IX_ISSUE_START=off" "got: ${_OUT}"
else
  pass "start/IX_ISSUE_START=off"
fi

# A short prompt ("hi", "continue") is not a task description.
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
if printf '%s' "${_OUT}" | grep -q "Starting points"; then
  fail "start/a short prompt gets none" "got: ${_OUT}"
else
  pass "start/a short prompt gets none"
fi

run_hook ix-briefing.sh "${_START_FIXTURE}" IX_MOCK_FAIL=1
if printf '%s' "${_OUT}" | grep -q "Starting points"; then
  fail "start/ix failure degrades gracefully" "got: ${_OUT}"
else
  pass "start/ix failure degrades gracefully"
fi

# With a briefing too, both reach the model.
run_hook ix-briefing.sh "${_START_FIXTURE}"
assert_additional_context "start/starting points beside the session briefing" "[ix] Session briefing:"
assert_additional_context "start/session briefing beside the starting points" "[ix] Starting points for this task"

# ── Optional: the start-points block can end with one line naming ix commands ─
# Off by default (the model never ran `ix` after reading it). With
# IX_BRIEFING_TOOL_HINT=on it closes the start-points block, and only that block.
_TOOL_HINT="Ix also answers in this shell: ix callers <symbol> / ix impact <symbol> (who uses it, what breaks if it changes), ix locate <name> (where it is defined). Read-only; cheaper than repeated grep for common names."
_start_ctx() { echo "${_OUT}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null || true; }

# Default: the start points go in without the hint.
run_hook ix-briefing.sh "${_START_FIXTURE}" IX_ANNOTATE_MODE=off IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
assert_additional_context "start/default keeps the start points" "[ix] Starting points for this task"
if printf '%s' "$(_start_ctx)" | grep -q "ix callers"; then
  fail "start/no tool hint by default" "got: ${_OUT}"
else
  pass "start/no tool hint by default"
fi

run_hook ix-briefing.sh "${_START_FIXTURE}" IX_BRIEFING_TOOL_HINT=on IX_ANNOTATE_MODE=off \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
assert_additional_context "start/tool hint with the starting points" "${_TOOL_HINT}"
_ctx=$(_start_ctx)
_expected="[ix] Starting points for this task, from Ix's graph (a starting point, not a restriction; verify anything you rely on):
$(cat "${FX_IX}/context_lean.txt")
${_TOOL_HINT}"
# The empty briefing adds nothing after the block.
if [ "${_ctx}" = "${_expected}" ]; then
  pass "start/tool hint is the block's last line"
else
  fail "start/tool hint is the block's last line" "got: ${_ctx}"
fi
if [ "$(printf '%s\n' "${_ctx}" | grep -c 'ix callers')" -eq 1 ]; then
  pass "start/tool hint is one line"
else
  fail "start/tool hint is one line" "got: ${_ctx}"
fi

# A briefing of parse events only is dropped; the start points and the hint
# still go in, and nothing else.
run_hook ix-briefing.sh "${_START_FIXTURE}" IX_BRIEFING_TOOL_HINT=on IX_ANNOTATE_MODE=off \
  IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_parsed_changes_only.txt"
_ctx=$(_start_ctx)
if [ "${_RC}" -eq 0 ] && [ "${_ctx}" = "${_expected}" ]; then
  pass "start/start points without a parse-only briefing"
else
  fail "start/start points without a parse-only briefing" "got: ${_ctx:0:400}"
fi

# With a session briefing too: the hint closes the start points, before it.
run_hook ix-briefing.sh "${_START_FIXTURE}" IX_BRIEFING_TOOL_HINT=on IX_ANNOTATE_MODE=off
_ctx=$(_start_ctx)
_before="${_ctx%%\[ix\] Session briefing:*}"
if [ "${_before}" != "${_ctx}" ] && [ "${_before}" = "${_expected}"$'\n' ]; then
  pass "start/tool hint before the session briefing"
else
  fail "start/tool hint before the session briefing" "got: ${_ctx:0:400}"
fi

# No start points, no hint: a briefing-only prompt stays as it was.
run_hook ix-briefing.sh "${_START_FIXTURE}" IX_BRIEFING_TOOL_HINT=on IX_MOCK_CONTEXT_FILE="${FX_IX}/context_lean_none.txt"
assert_additional_context "start/briefing still injected without start points" "[ix] Session briefing:"
if printf '%s' "$(_start_ctx)" | grep -q "ix callers"; then
  fail "start/no tool hint without start points" "got: ${_OUT}"
else
  pass "start/no tool hint without start points"
fi
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" IX_BRIEFING_TOOL_HINT=on
if printf '%s' "${_OUT}" | grep -q "ix callers"; then
  fail "start/no tool hint on a short prompt" "got: ${_OUT}"
else
  pass "start/no tool hint on a short prompt"
fi
run_hook ix-briefing.sh "${_START_FIXTURE}" IX_BRIEFING_TOOL_HINT=on IX_ISSUE_START=off
if printf '%s' "${_OUT}" | grep -q "ix callers"; then
  fail "start/no tool hint with IX_ISSUE_START=off" "got: ${_OUT}"
else
  pass "start/no tool hint with IX_ISSUE_START=off"
fi

for _hint_off in off 0 false; do
  run_hook ix-briefing.sh "${_START_FIXTURE}" IX_BRIEFING_TOOL_HINT="${_hint_off}" \
    IX_ANNOTATE_MODE=off IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
  assert_additional_context "start/IX_BRIEFING_TOOL_HINT=${_hint_off} keeps the start points" \
    "[ix] Starting points for this task"
  if printf '%s' "$(_start_ctx)" | grep -q "ix callers"; then
    fail "start/IX_BRIEFING_TOOL_HINT=${_hint_off} drops the hint" "got: ${_OUT}"
  else
    pass "start/IX_BRIEFING_TOOL_HINT=${_hint_off} drops the hint"
  fi
done
for _hint_on in on 1 true; do
  run_hook ix-briefing.sh "${_START_FIXTURE}" IX_BRIEFING_TOOL_HINT="${_hint_on}" \
    IX_ANNOTATE_MODE=off IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
  assert_additional_context "start/IX_BRIEFING_TOOL_HINT=${_hint_on} adds the hint" "${_TOOL_HINT}"
done

# ═════════════════════════════════════════════════════════════════════════════
# ix-annotate.sh — Stop hook attribution
#
# Fires on: Stop (synchronous, before ix-map.sh)
# Fires when: IX_ANNOTATE_MODE=brief AND at least one ledger entry with
#             ctx_chars > 0 exists for this session
#
# No-ops:
#   - IX_ANNOTATE_MODE=off → silent
#   - IX_ANNOTATE_CHANNEL=modelSuffix → silent (model writes its own line)
#   - No ledger entries with ctx_chars > 0 → nothing to report
#
# Expected summary content by hook type:
#   Grep intercepted      → "Ix surfaced a graph-backed match ..."
#   Bash intercepted      → "Ix turned shell grep ... into a graph-aware search ..."
#   Glob intercepted      → "Ix surveyed ... with inventory and highlighted likely targets."
#   Edit intercepted      → "Ix checked impact ... and flagged high risk ..."
#   Briefing fired        → "Ix loaded project context up front ..."
#
# Manual smoke test: see SMOKE_TESTS.md § ix-annotate.sh
# ═════════════════════════════════════════════════════════════════════════════
section "ix-annotate.sh"

_annotate_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_annotate_home="${_annotate_tmp}/home"
mkdir -p "${_annotate_home}"
_STOP_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"test-session-001"}' > "${_STOP_FIXTURE}"

_seed_rc=0
env \
  HOME="${_annotate_home}" \
  TMPDIR="${_annotate_tmp}" \
  IX_HEALTH_CACHE="${_annotate_tmp}/ix-healthy" \
  IX_MAP_LOCK_PATH="${_annotate_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="on" \
  IX_ERROR_MODE="off" \
  IX_BLOCK_ON_HIGH_CONFIDENCE="1" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" >/dev/null 2>/dev/null || _seed_rc=$?

if [ "${_seed_rc}" -ne 0 ]; then
  fail "annotate/seed ledger" "expected intercept hook to succeed, got ${_seed_rc}"
else
  _RC=0
  _OUT=$(env \
    HOME="${_annotate_home}" \
    TMPDIR="${_annotate_tmp}" \
    IX_LEDGER_MODE="on" \
    IX_ERROR_MODE="off" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
  # The summary goes to the person, not into the model's context: it describes
  # a turn the model just took, so a copy addressed to the model is a line it
  # pays for and cannot use. (IX_ANNOTATE_CHANNEL=both brings back the
  # model-facing attribution instruction in ix-briefing.sh, not a Stop copy.)
  _HOOK_EVENT="Stop"
  check_host_schema "ix-annotate.sh default channel"
  assert_system_message "annotate/default emits visible ix summary" "Ix surfaced a graph-backed match for AuthService"
  # A Stop hook's model channel (hookSpecificOutput.additionalContext) makes
  # Claude take another turn, and a top-level additionalContext is ignored.
  # Neither belongs on an attribution note.
  if echo "${_OUT}" | jq -e 'has("additionalContext") or (.hookSpecificOutput? | has("additionalContext")?)' >/dev/null 2>&1; then
    fail "annotate/default sends no model context from Stop" "output: ${_OUT:0:140}"
  else
    pass "annotate/default sends no model context from Stop"
  fi

  for _ch in additionalContext both; do
    _RC=0
    _OUT=$(env \
      HOME="${_annotate_home}" \
      TMPDIR="${_annotate_tmp}" \
      IX_ANNOTATE_MODE="brief" \
      IX_ANNOTATE_CHANNEL="${_ch}" \
      IX_LEDGER_MODE="on" \
      IX_ERROR_MODE="off" \
      PATH="${TESTS_DIR}:${PATH}" \
      bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
    check_host_schema "ix-annotate.sh channel=${_ch}"
    assert_system_message "annotate/channel=${_ch} falls back to systemMessage" "Ix surfaced a graph-backed match for AuthService"
    assert_no_hook_specific_output "annotate/channel=${_ch} sends no Stop additionalContext"
  done

  _RC=0
  _OUT=$(env \
    HOME="${_annotate_home}" \
    TMPDIR="${_annotate_tmp}" \
    IX_ANNOTATE_MODE="brief" \
    IX_ANNOTATE_CHANNEL="systemMessage" \
    IX_LEDGER_MODE="on" \
    IX_ERROR_MODE="off" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
  assert_system_message "annotate/stop hook emits ix summary" "Ix surfaced a graph-backed match for AuthService"
  assert_no_hook_specific_output "annotate/stop hook uses top-level output contract"

  _RC=0
  _OUT=$(env \
    HOME="${_annotate_home}" \
    TMPDIR="${_annotate_tmp}" \
    IX_ANNOTATE_MODE="brief" \
    IX_ANNOTATE_CHANNEL="modelSuffix" \
    IX_LEDGER_MODE="on" \
    IX_ERROR_MODE="off" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
  assert_empty "annotate/modelSuffix mode stays silent"

  _RC=0
  _OUT=$(env \
    HOME="${_annotate_home}" \
    TMPDIR="${_annotate_tmp}" \
    IX_ANNOTATE_MODE="off" \
    IX_ANNOTATE_CHANNEL="systemMessage" \
    IX_LEDGER_MODE="on" \
    IX_ERROR_MODE="off" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
  assert_empty "annotate/off mode stays silent"
fi

_annotate_missing_ledger_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_annotate_missing_ledger_home="${_annotate_missing_ledger_tmp}/home"
mkdir -p "${_annotate_missing_ledger_home}"
_annotate_missing_ledger_lib="${_annotate_missing_ledger_tmp}/index.sh"
cat > "${_annotate_missing_ledger_lib}" <<EOF
#!/usr/bin/env bash
source "${HOOKS_DIR}/ix-errors.sh" 2>/dev/null || true
source "${HOOKS_DIR}/ix-lib.sh"
EOF

_RC=0
_OUT=$(env \
  HOME="${_annotate_missing_ledger_home}" \
  TMPDIR="${_annotate_missing_ledger_tmp}" \
  IX_ANNOTATE_MODE="brief" \
  IX_ANNOTATE_CHANNEL="systemMessage" \
  IX_LEDGER_MODE="on" \
  IX_ERROR_MODE="off" \
  IX_HOOK_LIB_INDEX="${_annotate_missing_ledger_lib}" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
assert_system_message "annotate/missing ledger helper emits fallback" "ledger helpers are missing"

_annotate_edit_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_annotate_edit_home="${_annotate_edit_tmp}/home"
mkdir -p "${_annotate_edit_home}"

_seed_edit_rc=0
env \
  HOME="${_annotate_edit_home}" \
  TMPDIR="${_annotate_edit_tmp}" \
  IX_HEALTH_CACHE="${_annotate_edit_tmp}/ix-healthy" \
  IX_MAP_LOCK_PATH="${_annotate_edit_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="on" \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-pre-edit.sh" < "${FX_IN}/edit_high_risk.json" >/dev/null 2>/dev/null || _seed_edit_rc=$?

if [ "${_seed_edit_rc}" -ne 0 ]; then
  fail "annotate/seed edit ledger" "expected pre-edit hook to succeed, got ${_seed_edit_rc}"
else
  _RC=0
  _OUT=$(env \
    HOME="${_annotate_edit_home}" \
    TMPDIR="${_annotate_edit_tmp}" \
    IX_ANNOTATE_MODE="brief" \
    IX_ANNOTATE_CHANNEL="systemMessage" \
    IX_LEDGER_MODE="on" \
    IX_ERROR_MODE="off" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
  assert_system_message "annotate/edit attribution summary" "Ix checked impact for auth.ts and flagged high risk"
fi

_annotate_low_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_annotate_low_home="${_annotate_low_tmp}/home"
mkdir -p "${_annotate_low_home}"

_seed_low_rc=0
env \
  HOME="${_annotate_low_home}" \
  TMPDIR="${_annotate_low_tmp}" \
  IX_HEALTH_CACHE="${_annotate_low_tmp}/ix-healthy" \
  IX_MAP_LOCK_PATH="${_annotate_low_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="on" \
  IX_ERROR_MODE="off" \
  IX_MOCK_IMPACT_FILE="${FX_IX}/impact_low.json" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-pre-edit.sh" < "${FX_IN}/edit_high_risk.json" >/dev/null 2>/dev/null || _seed_low_rc=$?

if [ "${_seed_low_rc}" -ne 0 ]; then
  fail "annotate/seed low-risk edit ledger" "expected low-risk pre-edit hook to succeed, got ${_seed_low_rc}"
else
  _RC=0
  _OUT=$(env \
    HOME="${_annotate_low_home}" \
    TMPDIR="${_annotate_low_tmp}" \
    IX_ANNOTATE_MODE="brief" \
    IX_ANNOTATE_CHANNEL="systemMessage" \
    IX_LEDGER_MODE="on" \
    IX_ERROR_MODE="off" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
  assert_system_message "annotate/low-risk edit attribution summary" "confirmed it was low risk"
fi

_annotate_zero_ctx_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_annotate_zero_ctx_home="${_annotate_zero_ctx_tmp}/home"
mkdir -p "${_annotate_zero_ctx_home}"

env \
  HOME="${_annotate_zero_ctx_home}" \
  TMPDIR="${_annotate_zero_ctx_tmp}" \
  IX_LEDGER_MODE="on" \
  IX_ERROR_MODE="off" \
  bash -c '
    source "'"${HOOKS_DIR}"'/ix-ledger.sh"
    INPUT='"'"'{"session_id":"test-session-001"}'"'"'
    ix_ledger_append "PreToolUse" "Grep" "0" "text,locate" "1" "" "5"
  ' >/dev/null 2>/dev/null

_RC=0
_OUT=$(env \
  HOME="${_annotate_zero_ctx_home}" \
  TMPDIR="${_annotate_zero_ctx_tmp}" \
  IX_ANNOTATE_MODE="brief" \
  IX_ANNOTATE_CHANNEL="systemMessage" \
  IX_LEDGER_MODE="on" \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-annotate.sh" < "${_STOP_FIXTURE}" 2>/dev/null) || _RC=$?
assert_empty "annotate/zero-ctx records stay silent"

# ═════════════════════════════════════════════════════════════════════════════
# ix not in PATH — one-time systemMessage notification
#
# Fires on: any hook that calls ix_health_check when ix is not in PATH
# Fires when: first hook fire in a session with no ix binary
# No-ops: subsequent fires in the same session (sentinel file prevents repeat)
# ═════════════════════════════════════════════════════════════════════════════
section "ix unavailable notification"

# `ix` has to be unfindable here — and everything else the hook needs has to
# stay findable. Replacing PATH wholesale with `/usr/bin:/bin` did the first and
# broke the second anywhere those two directories are not self-sufficient: on
# Git Bash for Windows the coreutils live under `/mingw64/bin`, so the hook
# exited 127 before it could detect anything, and both cases below failed for a
# reason that had nothing to do with the code under test (#20).
#
# Drop only the directories that actually hold an `ix`, and leave the rest of
# PATH alone. Portable, and it still leaves `ix` unfindable when there is no ix
# installed at all — in which case PATH comes back unchanged and the cases are
# testing the same thing they always were.
_path_without_ix() {
  local _out="" _dir
  local IFS=:
  for _dir in ${PATH}; do
    [ -n "${_dir}" ] || continue
    # `-e`/`-L` rather than `-x`: a dangling symlink named `ix` is not
    # executable, so an `-x` test keeps its directory — and then the hook finds
    # a broken `ix` instead of no `ix`, which is a third state neither case
    # here is about. One such symlink from an old npm install was enough to
    # make this section fail while looking like a hook bug.
    if [ -e "${_dir}/ix" ] || [ -L "${_dir}/ix" ] \
      || [ -e "${_dir}/ix.exe" ] || [ -L "${_dir}/ix.exe" ]; then
      continue
    fi
    _out="${_out:+${_out}:}${_dir}"
  done
  printf '%s' "${_out}"
}
_NO_IX_PATH=$(_path_without_ix)

_no_ix_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
_RC=0
_OUT=$(env \
  TMPDIR="${_no_ix_tmp}" \
  IX_HEALTH_CACHE="${_no_ix_tmp}/ix-healthy" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  PATH="${_NO_IX_PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" 2>/dev/null) || _RC=$?

_notify_name="unavailable/first hook fire emits systemMessage"
if [ "${_RC}" -ne 0 ]; then
  fail "${_notify_name}" "expected exit 0, got ${_RC}"
elif [ -z "${_OUT}" ]; then
  fail "${_notify_name}" "expected systemMessage JSON, got nothing"
elif ! echo "${_OUT}" | jq -e '.systemMessage' >/dev/null 2>&1; then
  fail "${_notify_name}" "expected .systemMessage key — output: ${_OUT:0:100}"
else
  pass "${_notify_name}"
fi

# Second fire with same sentinel file → should be silent
_RC2=0
_OUT2=$(env \
  TMPDIR="${_no_ix_tmp}" \
  IX_HEALTH_CACHE="${_no_ix_tmp}/ix-healthy" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  PATH="${_NO_IX_PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" 2>/dev/null) || _RC2=$?

_silence_name="unavailable/subsequent hook fires are silent"
if [ "${_RC2}" -ne 0 ]; then
  fail "${_silence_name}" "expected exit 0, got ${_RC2}"
elif [ -n "${_OUT2}" ]; then
  fail "${_silence_name}" "expected no output on 2nd fire, got: ${_OUT2:0:100}"
else
  pass "${_silence_name}"
fi

# ═════════════════════════════════════════════════════════════════════════════
# ix-bash.sh: pattern extraction regex portability
# ═════════════════════════════════════════════════════════════════════════════
# Guards against a regression where the sed regexes in `hooks/ix-bash.sh`
# used GNU-only `\s` / `\S` escapes. On macOS BSD sed those are treated as
# literal characters, the regexes silently fail to match whitespace, and
# `PATTERN` falls back to the full `SEARCH_CMD` instead of just the grep
# argument — leading to bogus `ix text + ix locate` queries on every
# macOS Bash grep/rg intercept. Also guards against greedy quoted-argument
# extraction selecting a later quoted path or glob instead of the actual
# search pattern. The hook is invoked directly here (not via `run_hook`) to
# bypass the harness's pre-existing `mktemp -d -p` failures on BSD mktemp;
# this section therefore runs on both Linux and macOS.
section "ix-bash.sh pattern extraction"

_ext_tmp=$(mktemp -d 2>/dev/null || mktemp -d -t ixextXXXXXX)

# _ext_case <label> <command> <expected_pattern_or_empty>
# - expected_pattern non-empty → assert IX_DEBUG_LOG contains
#   `PATTERN extracted='<expected>'` exactly
# - expected_pattern empty     → assert hook produced no stdout (skip path)
_ext_case() {
  local _label="$1" _cmd="$2" _expected_pattern="$3"
  local _fx="${_ext_tmp}/input.json"
  local _log="${_ext_tmp}/ix.log"
  : > "$_log"
  jq -n --arg c "$_cmd" '{"tool_name":"Bash","tool_input":{"command":$c},"cwd":"/tmp"}' > "$_fx"
  local _out
  _out=$(env \
    TMPDIR="${_ext_tmp}" \
    IX_HEALTH_CACHE="${_ext_tmp}/ix-healthy" \
    IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="off" \
    IX_DEBUG_LOG="${_log}" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-bash.sh" < "$_fx" 2>/dev/null) || true
  if [ -z "$_expected_pattern" ]; then
    if [ -z "$_out" ]; then
      pass "$_label"
    else
      fail "$_label" "expected no output, got: ${_out:0:120}"
    fi
  else
    if grep -qF "PATTERN extracted='${_expected_pattern}'" "$_log"; then
      pass "$_label"
    else
      local _actual
      _actual=$(grep -F "PATTERN extracted=" "$_log" | tail -1)
      fail "$_label" "expected 'PATTERN extracted=${_expected_pattern}'; got: ${_actual:-<none>}"
    fi
  fi
}

_ext_case "bash-pattern/double-quoted"   'grep "AuthService" src/'  "AuthService"
_ext_case "bash-pattern/single-quoted"   "grep 'AuthService' src/"  "AuthService"
_ext_case "bash-pattern/unquoted-flags"  'grep -rn AuthService src/' "AuthService"
_ext_case "bash-pattern/rg-equals-flag"  'rg --type=ts AuthService'  "AuthService"
_ext_case "bash-pattern/rg-bare"         'rg AuthService'            "AuthService"
_ext_case "bash-pattern/multiword"       'grep "hello world" docs/'  "hello world"
_ext_case "bash-pattern/quoted-path"     'grep "AuthService" "docs/api spec.md"' "AuthService"
_ext_case "bash-pattern/quoted-glob"     'rg "AuthService" --glob "*.ts"' "AuthService"
_ext_case "bash-pattern/short-skips"     'grep ab /tmp/foo'          ""

rm -rf "${_ext_tmp}"

# ═════════════════════════════════════════════════════════════════════════════
# ix_now_ms: poisoned-cache regression
# ═════════════════════════════════════════════════════════════════════════════
# Guards against a previously-shipped regression where `date +%s%3N` on macOS
# BSD `date` emits a literal `...3N` suffix and caused
# `$(( $(ix_now_ms) - _t0 ))` to abort under `set -euo pipefail`.
# Writing `gnu_date` into the cache simulates BOTH a dotfile/env poisoning
# attack and a cache that became stale when the user switched platforms.
# The hook must still exit 0 and produce valid output regardless.
section "ix_now_ms poisoned cache"

_poison_tmp=$(mktemp -d 2>/dev/null || mktemp -d -t ixpoisonXXXXXX)
_poison_cache_dir="${_poison_tmp}/ix-plugin-cache-$(id -u)"
mkdir -p "${_poison_cache_dir}"
chmod 700 "${_poison_cache_dir}"
printf '%s\n' "gnu_date" > "${_poison_cache_dir}/now-ms-backend"

_poison_name="ix_now_ms/poisoned gnu_date backend degrades gracefully"
_RC=0
_OUT=$(env \
  TMPDIR="${_poison_tmp}" \
  IX_HEALTH_CACHE="${_poison_tmp}/ix-healthy" \
  IX_MAP_DEBOUNCE_FILE="${_poison_tmp}/ix-map-last" \
  IX_MAP_LOCK_PATH="${_poison_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" 2>/dev/null) || _RC=$?

if [ "${_RC}" -ne 0 ]; then
  fail "${_poison_name}" "expected exit 0 under poisoned cache, got ${_RC}"
else
  pass "${_poison_name}"
fi
rm -rf "${_poison_tmp}"

# FIFO at the cache path must not hang a hook. A plain `cat` on a FIFO with no
# writer blocks forever; `ix_now_ms` guards with `-f` + `! -L` and `head -c`
# so the hook should ignore the FIFO, probe fresh, and return within seconds.
_fifo_tmp=$(mktemp -d 2>/dev/null || mktemp -d -t ixfifoXXXXXX)
_fifo_cache_dir="${_fifo_tmp}/ix-plugin-cache-$(id -u)"
mkdir -p "${_fifo_cache_dir}"
chmod 700 "${_fifo_cache_dir}"
mkfifo "${_fifo_cache_dir}/now-ms-backend"

_fifo_name="ix_now_ms/FIFO at cache path does not block"
_fifo_t0=$(date +%s)
_RC=0
_OUT=$(env \
  TMPDIR="${_fifo_tmp}" \
  IX_HEALTH_CACHE="${_fifo_tmp}/ix-healthy" \
  IX_MAP_DEBOUNCE_FILE="${_fifo_tmp}/ix-map-last" \
  IX_MAP_LOCK_PATH="${_fifo_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" 2>/dev/null) || _RC=$?
_fifo_elapsed=$(( $(date +%s) - _fifo_t0 ))

if [ "${_fifo_elapsed}" -ge 3 ]; then
  fail "${_fifo_name}" "hook took ${_fifo_elapsed}s — likely blocked reading FIFO"
elif [ "${_RC}" -ne 0 ]; then
  fail "${_fifo_name}" "expected exit 0, got ${_RC}"
else
  pass "${_fifo_name}"
fi
rm -rf "${_fifo_tmp}"

# Symlink at the cache path must be ignored (not followed and read).
_sym_tmp=$(mktemp -d 2>/dev/null || mktemp -d -t ixsymXXXXXX)
_sym_cache_dir="${_sym_tmp}/ix-plugin-cache-$(id -u)"
mkdir -p "${_sym_cache_dir}"
chmod 700 "${_sym_cache_dir}"
ln -s /etc/passwd "${_sym_cache_dir}/now-ms-backend"

_sym_name="ix_now_ms/symlink at cache path is rejected"
_RC=0
_OUT=$(env \
  TMPDIR="${_sym_tmp}" \
  IX_HEALTH_CACHE="${_sym_tmp}/ix-healthy" \
  IX_MAP_DEBOUNCE_FILE="${_sym_tmp}/ix-map-last" \
  IX_MAP_LOCK_PATH="${_sym_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" 2>/dev/null) || _RC=$?

if [ "${_RC}" -ne 0 ]; then
  fail "${_sym_name}" "expected exit 0 under symlinked cache, got ${_RC}"
else
  pass "${_sym_name}"
fi
rm -rf "${_sym_tmp}"

# Cache directory pre-created as a symlink simulates a co-tenant pointing
# our cache location at a directory they control. `ix_now_ms` must detect
# this (via `! -L` on the dir), disable the cache, and still return a valid
# timestamp by probing inline.
_hijack_tmp=$(mktemp -d 2>/dev/null || mktemp -d -t ixhijackXXXXXX)
_hijack_target=$(mktemp -d 2>/dev/null || mktemp -d -t ixhijacktgtXXXXXX)
ln -s "${_hijack_target}" "${_hijack_tmp}/ix-plugin-cache-$(id -u)"

_hijack_name="ix_now_ms/symlinked cache dir disables cache safely"
_RC=0
_OUT=$(env \
  TMPDIR="${_hijack_tmp}" \
  XDG_STATE_HOME="${_hijack_tmp}/state" \
  IX_HEALTH_CACHE="${_hijack_tmp}/ix-healthy" \
  IX_MAP_DEBOUNCE_FILE="${_hijack_tmp}/ix-map-last" \
  IX_MAP_LOCK_PATH="${_hijack_tmp}/ix-map.lock" \
  IX_LEDGER_MODE="off" \
  IX_ERROR_MODE="off" \
  PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" 2>/dev/null) || _RC=$?

if [ "${_RC}" -ne 0 ]; then
  fail "${_hijack_name}" "expected exit 0 under symlinked cache dir, got ${_RC}"
else
  pass "${_hijack_name}"
fi
rm -rf "${_hijack_tmp}" "${_hijack_target}"

# ═════════════════════════════════════════════════════════════════════════════
# ix-map.sh / ix-ingest.sh — the guarded automatic map
#
# Fires on: Stop (ix-map.sh), PostToolUse edits (ix-ingest.sh). Both go through
# ix_request_auto_map: git root of the payload cwd (not $HOME), only a project
# `ix status` reports as mapped, per-root debounce in the per-user state dir,
# then a detached `ix map <root> --silent` from the root with IX_AUTO_MAP=1.
# The mock appends one line per `ix map` to IX_MOCK_MAP_LOG.
# ═════════════════════════════════════════════════════════════════════════════
section "guarded automatic map"

_am_base=$(mktemp -d -p "${TEST_TMPDIR}")
_am_base=$(cd -P "${_am_base}" && pwd)
_am_new_repo() {
  local _d="${_am_base}/$1"
  mkdir -p "${_d}/src"
  git -C "${_d}" init -q 2>/dev/null
  : > "${_d}/src/app.ts"
  printf '%s' "${_d}"
}
_AM_REPO_A=$(_am_new_repo repo-a)
_AM_REPO_B=$(_am_new_repo repo-b)
_AM_HOME_REPO=$(_am_new_repo home)
_AM_PLAIN="${_am_base}/not-a-repo"; mkdir -p "${_AM_PLAIN}"
_AM_FAKE_HOME="${_am_base}/fake-home"; mkdir -p "${_AM_FAKE_HOME}"

# run_automap <hook> <state_dir> <payload_json> [KEY=VAL ...]
# State (TMPDIR → per-user state dir) is passed in so a test can share it
# across calls to exercise the debounce. Sets _RC, _OUT, _IX_DEBUG_LOG.
run_automap() {
  local _hook="${HOOKS_DIR}/$1" _state="$2" _payload="$3"; shift 3
  _IX_DEBUG_LOG="${_state}/ix-hooks.log"
  _RC=0
  _OUT=$(printf '%s' "${_payload}" | env \
    TMPDIR="${_state}" \
    HOME="${_AM_FAKE_HOME}" \
    IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="off" \
    IX_DEBUG_LOG="${_IX_DEBUG_LOG}" \
    IX_MOCK_MAP_LOG="${_state}/map.log" \
    IX_MOCK_MAPPED_ROOTS="${_AM_REPO_A}:${_AM_REPO_B}:${_AM_HOME_REPO}" \
    "$@" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${_hook}" 2>/dev/null) || _RC=$?
}

# The map is detached, so it may land just after the hook returns.
_am_wait_maps() {
  local _log="$1" _want="$2" _i=0
  while [ "${_i}" -lt 50 ]; do
    if [ -f "${_log}" ] && [ "$(wc -l < "${_log}")" -ge "${_want}" ]; then return 0; fi
    sleep 0.1; _i=$(( _i + 1 ))
  done
  return 1
}
_am_map_count() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

# assert_no_map <name> <state_dir> <log needle>
assert_no_map() {
  local _name="$1" _state="$2" _needle="$3"
  sleep 0.3
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"
  elif [ -n "${_OUT}" ]; then
    fail "${_name}" "expected no output, got: ${_OUT:0:100}"
  elif [ "$(_am_map_count "${_state}/map.log")" -ne 0 ]; then
    fail "${_name}" "ix map ran: $(head -1 "${_state}/map.log")"
  elif ! grep -Fq -- "${_needle}" "${_IX_DEBUG_LOG}" 2>/dev/null; then
    fail "${_name}" "debug log missing '${_needle}'"
  else
    pass "${_name}"
  fi
}

# assert_mapped <name> <state_dir> <root> <expected count>
assert_mapped() {
  local _name="$1" _state="$2" _root="$3" _want="$4" _line
  if [ "${_RC}" -ne 0 ]; then
    fail "${_name}" "expected exit 0, got ${_RC}"; return
  fi
  if ! _am_wait_maps "${_state}/map.log" "${_want}"; then
    fail "${_name}" "expected ${_want} ix map call(s), saw $(_am_map_count "${_state}/map.log")"; return
  fi
  sleep 0.2
  if [ "$(_am_map_count "${_state}/map.log")" -ne "${_want}" ]; then
    fail "${_name}" "expected exactly ${_want} ix map call(s), saw $(_am_map_count "${_state}/map.log")"; return
  fi
  _line=$(tail -1 "${_state}/map.log")
  if [ "${_line}" != "argv=map ${_root} --silent | IX_AUTO_MAP=1 | cwd=${_root}" ]; then
    fail "${_name}" "unexpected map call: ${_line}"; return
  fi
  pass "${_name}"
}

_am_stop() { printf '{"session_id":"s","hook_event_name":"Stop","cwd":"%s"}' "$1"; }
_am_edit() { printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"},"cwd":"%s"}' "$2" "$1"; }

_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-map.sh "${_s}" "$(_am_stop "${_AM_PLAIN}")"
assert_no_map "automap/not a git repo → no map" "${_s}" "AUTOMAP skip: no git root"

_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-map.sh "${_s}" "$(_am_stop "${_AM_HOME_REPO}")" HOME="${_AM_HOME_REPO}"
assert_no_map "automap/root is \$HOME → no map" "${_s}" "AUTOMAP skip: no git root"

_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-map.sh "${_s}" "$(_am_stop "${_AM_REPO_A}")" IX_MOCK_MAPPED_ROOTS="${_AM_REPO_B}"
assert_no_map "automap/graphCompleted false → no map" "${_s}" "is not mapped"

# A backend that answers `ix status` with an error instead of JSON.
_am_bad_status="${_am_base}/bad-status"; mkdir -p "${_am_bad_status}"
printf '#!/usr/bin/env bash\n[ "$1" = status ] && { echo "backend unreachable"; exit 1; }\nexec "%s/mock-ix.sh" "$@"\n' "${TESTS_DIR}" > "${_am_bad_status}/ix"
chmod +x "${_am_bad_status}/ix"
_s=$(mktemp -d -p "${TEST_TMPDIR}")
_RC=0
_IX_DEBUG_LOG="${_s}/ix-hooks.log"
_OUT=$(_am_stop "${_AM_REPO_A}" | env TMPDIR="${_s}" HOME="${_AM_FAKE_HOME}" IX_LEDGER_MODE=off IX_ERROR_MODE=off \
  IX_DEBUG_LOG="${_IX_DEBUG_LOG}" IX_MOCK_MAP_LOG="${_s}/map.log" IX_MOCK_MAPPED_ROOTS="${_AM_REPO_A}" \
  PATH="${_am_bad_status}:${PATH}" bash "${HOOKS_DIR}/ix-map.sh" 2>/dev/null) || _RC=$?
assert_no_map "automap/ix status failure → no map" "${_s}" "is not mapped"

_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-map.sh "${_s}" "$(_am_stop "${_AM_REPO_A}/src")"
assert_mapped "automap/mapped project → ix map <root> --silent, IX_AUTO_MAP=1, cwd root" "${_s}" "${_AM_REPO_A}" 1

run_automap ix-map.sh "${_s}" "$(_am_stop "${_AM_REPO_A}")"
assert_mapped "automap/second Stop inside debounce → no second map" "${_s}" "${_AM_REPO_A}" 1
assert_log_contains "automap/debounce logged" "AUTOMAP skip: debounce"

run_automap ix-map.sh "${_s}" "$(_am_stop "${_AM_REPO_B}")"
assert_mapped "automap/a different root is not debounced by the first" "${_s}" "${_AM_REPO_B}" 2

run_automap ix-map.sh "${_s}" "$(_am_stop "${_AM_REPO_A}")" IX_MAP_DEBOUNCE_SECONDS=0
assert_mapped "automap/after the debounce window the root maps again" "${_s}" "${_AM_REPO_A}" 3

if ls "${_s}"/ix-plugin-cache-*/automap/*.last >/dev/null 2>&1 \
   && [ ! -e "${_s}/ix-map-last" ] && [ ! -e "${_s}/ix-map.lock" ]; then
  pass "automap/debounce state is per root in the per-user state dir"
else
  fail "automap/debounce state is per root in the per-user state dir" "$(ls -R "${_s}" | head -20)"
fi

# ix-ingest.sh: never maps the edited file; at most the guarded root map.
_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-ingest.sh "${_s}" "$(_am_edit "${_AM_REPO_A}" "${_AM_REPO_A}/src/app.ts")"
assert_mapped "ingest/edit maps the project root, not the file" "${_s}" "${_AM_REPO_A}" 1

run_automap ix-ingest.sh "${_s}" "$(_am_edit "${_AM_REPO_A}" "${_AM_REPO_A}/src/app.ts")"
assert_mapped "ingest/edits share the per-root debounce" "${_s}" "${_AM_REPO_A}" 1

_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-ingest.sh "${_s}" "$(_am_edit "${_AM_REPO_A}" "${_AM_PLAIN}/scratch.ts")"
assert_no_map "ingest/edit outside the project → no map" "${_s}" "SKIP file outside project"

_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-ingest.sh "${_s}" "$(_am_edit "${_AM_PLAIN}" "${_AM_PLAIN}/scratch.ts")"
assert_no_map "ingest/edit in a non-git dir → no map" "${_s}" "AUTOMAP skip: no git root"

# The mock is as strict as the CLI about what these hooks used to send.
_RC=0; PATH="${TESTS_DIR}:${PATH}" ix map "${_AM_REPO_A}/src/app.ts" >/dev/null 2>"${_am_base}/err" || _RC=$?
if [ "${_RC}" -eq 1 ] && grep -q "Map path is not a directory" "${_am_base}/err"; then
  pass "mock/ix map <file> is rejected like the real CLI"
else
  fail "mock/ix map <file> is rejected like the real CLI" "rc=${_RC} err=$(cat "${_am_base}/err")"
fi
_RC=0; PATH="${TESTS_DIR}:${PATH}" ix locate AuthService --limit 5 --format json >/dev/null 2>"${_am_base}/err" || _RC=$?
if [ "${_RC}" -eq 1 ] && grep -q "unknown option '--limit'" "${_am_base}/err"; then
  pass "mock/ix locate --limit is rejected like the real CLI"
else
  fail "mock/ix locate --limit is rejected like the real CLI" "rc=${_RC} err=$(cat "${_am_base}/err")"
fi

# Caches live in the per-user state dir, keyed by root where per-project.
_s=$(mktemp -d -p "${TEST_TMPDIR}")
run_automap ix-briefing.sh "${_s}" "{\"session_id\":\"s\",\"prompt\":\"hi\",\"cwd\":\"${_AM_REPO_A}\"}"
run_automap ix-briefing.sh "${_s}" "{\"session_id\":\"s\",\"prompt\":\"hi\",\"cwd\":\"${_AM_REPO_B}\"}"
_am_state=$(ls -d "${_s}"/ix-plugin-cache-* 2>/dev/null | head -1)
if [ -n "${_am_state}" ] && [ "$(ls "${_am_state}"/briefing-* 2>/dev/null | wc -l | tr -d ' ')" -eq 2 ] \
   && [ -f "${_am_state}/healthy" ] && [ ! -e "${_s}/ix-briefing-cache" ] && [ ! -e "${_s}/ix-healthy" ] \
   && [ ! -e "${_s}/ix-pro" ]; then
  pass "state/briefing cache per root, health + pro in the per-user dir"
else
  fail "state/briefing cache per root, health + pro in the per-user dir" "$(ls -R "${_s}" | head -20)"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Host protocol — every hook's stdout is something Claude Code reads
#
# run_hook already schema-checks each output it captures (silently). This
# section makes the contract explicit: the validator rejects every shape the
# plugin used to print, and every hook path that prints anything, in both
# IX_HOOK_OUTPUT_STYLE values, prints a shape Claude Code 2.1.287 accepts.
# ═════════════════════════════════════════════════════════════════════════════
section "host protocol"

# expect_schema_violation <name> <event> <json> <needle>
expect_schema_violation() {
  local _v
  _v=$(host_schema_violations "$2" "$3")
  if [[ "${_v}" == *"$4"* ]]; then pass "$1"; else fail "$1" "expected '$4', got: ${_v:-<no violation>}"; fi
}
expect_schema_violation "schema/rejects top-level additionalContext (old augment shape)" \
  PreToolUse '{"additionalContext":"[ix] x"}' "unrecognized top-level key: additionalContext"
expect_schema_violation "schema/rejects top-level additionalContext on UserPromptSubmit (old briefing)" \
  UserPromptSubmit '{"additionalContext":"[ix] x"}' "unrecognized top-level key: additionalContext"
expect_schema_violation "schema/rejects permissionDecision block (old structured block)" \
  PreToolUse '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"block","reason":"r"}}' \
  "permissionDecision must be allow|deny|ask|defer, got: block"
expect_schema_violation "schema/rejects hookSpecificOutput.reason (old structured block)" \
  PreToolUse '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","reason":"r"}}' \
  "hookSpecificOutput.reason"
expect_schema_violation "schema/rejects permissionDecision allow (old structured augment)" \
  PreToolUse '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","additionalContext":"c"}}' \
  "policy: permissionDecision allow"
expect_schema_violation "schema/rejects a hookEventName that is not the firing event" \
  UserPromptSubmit '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"c"}}' \
  "!= firing event UserPromptSubmit"
expect_schema_violation "schema/rejects Stop additionalContext (forces a model turn)" \
  Stop '{"hookSpecificOutput":{"hookEventName":"Stop","additionalContext":"c"}}' "policy: Stop additionalContext"
expect_schema_violation "schema/rejects non-JSON stdout" PreToolUse 'not json' "not valid JSON"
for _ok in \
  'PreToolUse|{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"c"}}' \
  'PreToolUse|{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"r"}}' \
  'PreToolUse|{"decision":"block","reason":"r"}' \
  'UserPromptSubmit|{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"c"}}' \
  'Stop|{"systemMessage":"m"}'; do
  _v=$(host_schema_violations "${_ok%%|*}" "${_ok#*|}")
  if [ -z "${_v}" ]; then pass "schema/accepts ${_ok}"; else fail "schema/accepts ${_ok}" "${_v}"; fi
done

# assert_host_output <name> — non-empty stdout that Claude Code accepts for
# _HOOK_EVENT, and (unless 'any' is passed) carries model-visible content.
assert_host_output() {
  local _name="$1" _v
  if [ "${_RC}" -ne 0 ] || [ -z "${_OUT}" ]; then
    fail "${_name}" "expected output, rc=${_RC} out=${_OUT:0:80}"; return
  fi
  _v=$(host_schema_violations "${_HOOK_EVENT}" "${_OUT}")
  if [ -n "${_v}" ]; then fail "${_name}" "${_v}"; return; fi
  if ! echo "${_OUT}" | jq -e '(.hookSpecificOutput.additionalContext // .hookSpecificOutput.permissionDecisionReason // .reason // "") | length > 0' >/dev/null 2>&1; then
    fail "${_name}" "nothing reaches the model — output: ${_OUT:0:120}"; return
  fi
  pass "${_name}"
}

for _style in legacy structured; do
  run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" IX_HOOK_OUTPUT_STYLE="${_style}"
  assert_host_output "host/${_style}/UserPromptSubmit ix-briefing.sh"
  run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_HOOK_OUTPUT_STYLE="${_style}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
  assert_host_output "host/${_style}/PreToolUse ix-intercept.sh Grep block"
  run_hook ix-intercept.sh "${FX_IN}/grep_plain.json" IX_HOOK_OUTPUT_STYLE="${_style}" IX_BLOCK_ON_HIGH_CONFIDENCE=0
  assert_host_output "host/${_style}/PreToolUse ix-intercept.sh Grep augment"
  run_hook ix-intercept.sh "${FX_IN}/glob_path.json" IX_HOOK_OUTPUT_STYLE="${_style}" IX_BLOCK_ON_HIGH_CONFIDENCE=1
  assert_host_output "host/${_style}/PreToolUse ix-intercept.sh Glob block"
  run_hook ix-intercept.sh "${FX_IN}/glob_path.json" IX_HOOK_OUTPUT_STYLE="${_style}" IX_BLOCK_ON_HIGH_CONFIDENCE=0
  assert_host_output "host/${_style}/PreToolUse ix-intercept.sh Glob augment"
  run_hook ix-bash.sh "${_BASH_GREP_FIXTURE}" IX_HOOK_OUTPUT_STYLE="${_style}"
  assert_host_output "host/${_style}/PreToolUse ix-bash.sh"
  run_hook ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" IX_HOOK_OUTPUT_STYLE="${_style}"
  assert_host_output "host/${_style}/PreToolUse ix-pre-edit.sh"
done

# A Glob denial is all the model gets in place of the Glob result, so it must
# carry every entity ix returned, not the 5-name sample. The fixture has 7.
run_hook ix-intercept.sh "${FX_IN}/glob_path.json" IX_HOOK_OUTPUT_STYLE=structured IX_BLOCK_ON_HIGH_CONFIDENCE=1
_reason=$(echo "${_OUT}" | jq -r '.hookSpecificOutput.permissionDecisionReason // empty' 2>/dev/null || true)
_missing=""
for _n in AuthService login logout validateToken AuthConfig authMiddleware TokenPayload; do
  [[ "${_reason}" == *"${_n}"* ]] || _missing="${_missing} ${_n}"
done
if [ -z "${_reason}" ]; then
  fail "host/Glob deny reason lists every entity" "no deny reason — output: ${_OUT:0:140}"
elif [ -n "${_missing}" ]; then
  fail "host/Glob deny reason lists every entity" "missing:${_missing} — reason: ${_reason:0:200}"
else
  pass "host/Glob deny reason lists every entity"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Hook timing — one EXIT line per run in IX_DEBUG_LOG (hooks/lib/timing.sh)
#
# Each case runs the hook twice from identical fresh state: once without
# IX_DEBUG_LOG (the reference) and once with it. The timed run must print the
# same stdout, exit the same way, and leave exactly one line
#   [<ts>] [<hook>] EXIT ms=<int> rc=<rc> tool=<tool_name or ->
# ═════════════════════════════════════════════════════════════════════════════
section "hook timing"

# _timing_run <hook> <payload_file> <debug log path or ""> [KEY=VAL ...]
# Sets _RC and _OUT. An empty log path runs with IX_DEBUG_LOG unset.
_timing_run() {
  local _hook="$1" _input="$2" _log="$3"; shift 3
  local _run_tmp; _run_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
  local -a _log_env=(-u IX_DEBUG_LOG)
  [ -n "${_log}" ] && _log_env=(IX_DEBUG_LOG="${_log}")
  _RC=0
  _OUT=$(env -u CLAUDE_PROJECT_DIR "${_log_env[@]}" \
    TMPDIR="${_run_tmp}" \
    IX_HEALTH_CACHE="${_run_tmp}/ix-healthy" \
    IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="off" \
    "$@" \
    PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/${_hook}" < "${_input}" 2>/dev/null) || _RC=$?
}

# timed_case <name> <hook> <payload_file> <want_rc> <want_tool> [KEY=VAL ...]
timed_case() {
  local _name="$1" _hook="$2" _input="$3" _want_rc="$4" _want_tool="$5"; shift 5
  local _log _plain_out _plain_rc _lines _line _re
  _log="$(mktemp -d -p "${TEST_TMPDIR}")/ix-hooks.log"

  _timing_run "${_hook}" "${_input}" "" "$@"
  _plain_out="${_OUT}"; _plain_rc="${_RC}"
  _timing_run "${_hook}" "${_input}" "${_log}" "$@"

  _lines=$(grep -c ' EXIT ms=' "${_log}" 2>/dev/null || true)
  _line=$(grep ' EXIT ms=' "${_log}" 2>/dev/null | head -1 || true)
  _re="^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}\] \[${_hook%.sh}\] EXIT ms=[0-9]+ rc=${_want_rc} tool=${_want_tool}\$"
  if [ "${_plain_rc}" != "${_want_rc}" ]; then
    fail "${_name}" "reference run exited ${_plain_rc}, test expects ${_want_rc}"
  elif [ "${_RC}" != "${_plain_rc}" ]; then
    fail "${_name}" "exit code changed under IX_DEBUG_LOG: ${_plain_rc} -> ${_RC}"
  elif [ "${_OUT}" != "${_plain_out}" ]; then
    fail "${_name}" "stdout changed under IX_DEBUG_LOG: '${_plain_out:0:80}' -> '${_OUT:0:80}'"
  elif [ "${_lines:-0}" != "1" ]; then
    fail "${_name}" "expected exactly one EXIT line, got ${_lines:-0} — log: $(head -c 300 "${_log}" 2>/dev/null)"
  elif ! [[ "${_line}" =~ ${_re} ]]; then
    fail "${_name}" "EXIT line does not match: ${_line}"
  else
    pass "${_name}"
  fi
}

_tm_fixture() {
  local _f; _f=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
  printf '%s' "$1" > "${_f}"
  printf '%s' "${_f}"
}

# ix-briefing.sh (UserPromptSubmit payloads carry no tool_name)
timed_case "timing/briefing silent" ix-briefing.sh "${_USER_PROMPT_FIXTURE}" 0 - \
  IX_ISSUE_START=off IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing_empty.txt"
timed_case "timing/briefing injects" ix-briefing.sh "${_USER_PROMPT_FIXTURE}" 0 -

# ix-intercept.sh
timed_case "timing/intercept no tool_name" ix-intercept.sh "${_EMPTY_FIXTURE}" 0 -
timed_case "timing/intercept full path" ix-intercept.sh "${FX_IN}/grep_plain.json" 0 Grep
# A set -e failure: jq cannot parse the payload, the hook dies with jq's code.
_TM_BAD_JSON=$(_tm_fixture '{"tool_name": "Grep", not json')
_timing_run ix-intercept.sh "${_TM_BAD_JSON}" ""
timed_case "timing/intercept set -e failure keeps its exit code" ix-intercept.sh "${_TM_BAD_JSON}" "${_RC}" Grep
if [ "${_RC}" -eq 0 ]; then
  fail "timing/intercept bad payload is a set -e failure" "expected a non-zero exit, got 0"
else
  pass "timing/intercept bad payload is a set -e failure"
fi

# ix-bash.sh
timed_case "timing/bash not a search" ix-bash.sh "${_BASH_LS_FIXTURE}" 0 Bash
timed_case "timing/bash full path" ix-bash.sh "${_BASH_GREP_FIXTURE}" 0 Bash

# ix-pre-edit.sh
timed_case "timing/pre-edit skipped file type" ix-pre-edit.sh "${_EDIT_MD_FIXTURE}" 0 Edit
timed_case "timing/pre-edit full path" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" 0 Edit

# ix-dependents.sh — the IX_EDIT_DEPENDENTS=off switch exits before stdin is read
timed_case "timing/dependents off switch still logs" ix-dependents.sh "${_DEP_BASH_FIXTURE}" 0 - \
  IX_EDIT_DEPENDENTS=off
timed_case "timing/dependents no tool_name" ix-dependents.sh "${_EMPTY_FIXTURE}" 0 -
timed_case "timing/dependents full path" ix-dependents.sh "${_DEP_BASH_FIXTURE}" 0 Bash
# A read-only Bash command reads the payload, then skips ix hook; after a
# report it is a follow-up run (TMPDIR shared, so the marker carries over).
timed_case "timing/dependents read-only skip" ix-dependents.sh "${_DEP_GIT_DIFF}" 0 Bash
_tm_dep_state=$(mktemp -d -p "${TEST_TMPDIR}")
_timing_run ix-dependents.sh "${_DEP_SED_I}" "" TMPDIR="${_tm_dep_state}"
timed_case "timing/dependents read-only follow-up" ix-dependents.sh "${_DEP_GIT_DIFF}" 0 Bash \
  TMPDIR="${_tm_dep_state}"
if [ -n "${_OUT}" ]; then
  pass "timing/dependents read-only follow-up really ran ix hook"
else
  fail "timing/dependents read-only follow-up really ran ix hook" "no report printed"
fi

# The defaults: each off path exits before stdin is read, so tool is "-".
_switches_default
timed_case "timing/bash off by default" ix-bash.sh "${_BASH_GREP_FIXTURE}" 0 -
timed_case "timing/intercept Grep off by default" ix-intercept.sh "${FX_IN}/grep_plain.json" 0 -
timed_case "timing/intercept Glob off by default" ix-intercept.sh "${FX_IN}/glob_path.json" 0 -
timed_case "timing/pre-edit off by default" ix-pre-edit.sh "${FX_IN}/edit_high_risk.json" 0 -
timed_case "timing/dependents off by default" ix-dependents.sh "${_DEP_BASH_FIXTURE}" 0 -
_switches_on

# ix-ingest.sh / ix-map.sh — the guarded automatic map
_TM_EDIT_A=$(_tm_fixture "$(_am_edit "${_AM_REPO_A}" "${_AM_REPO_A}/src/app.ts")")
_TM_STOP_A=$(_tm_fixture "$(_am_stop "${_AM_REPO_A}")")
_TM_STOP_PLAIN=$(_tm_fixture "$(_am_stop "${_AM_PLAIN}")")
_tm_map_log="${_am_base}/timing-map.log"
_tm_map_env=(HOME="${_AM_FAKE_HOME}" IX_MOCK_MAP_LOG="${_tm_map_log}" IX_MOCK_MAPPED_ROOTS="${_AM_REPO_A}")
timed_case "timing/ingest no file_path" ix-ingest.sh "${_EMPTY_FIXTURE}" 0 - "${_tm_map_env[@]}"
timed_case "timing/ingest full path" ix-ingest.sh "${_TM_EDIT_A}" 0 Edit "${_tm_map_env[@]}"
timed_case "timing/map not a git repo" ix-map.sh "${_TM_STOP_PLAIN}" 0 - "${_tm_map_env[@]}"
timed_case "timing/map full path" ix-map.sh "${_TM_STOP_A}" 0 - "${_tm_map_env[@]}"
if _am_wait_maps "${_tm_map_log}" 1; then
  pass "timing/full map path really mapped"
else
  fail "timing/full map path really mapped" "no ix map call in ${_tm_map_log}"
fi

# ix-annotate.sh — empty stdin exits before the library is sourced; the full
# path reads a ledger seeded by a real intercept run (reading does not consume it).
_tm_ann=$(mktemp -d -p "${TEST_TMPDIR}")
mkdir -p "${_tm_ann}/home"
env HOME="${_tm_ann}/home" TMPDIR="${_tm_ann}" IX_HEALTH_CACHE="${_tm_ann}/ix-healthy" \
  IX_LEDGER_MODE="on" IX_ERROR_MODE="off" PATH="${TESTS_DIR}:${PATH}" \
  bash "${HOOKS_DIR}/ix-intercept.sh" < "${FX_IN}/grep_plain.json" >/dev/null 2>&1 || true
_TM_EMPTY_STDIN=$(_tm_fixture '')
timed_case "timing/annotate empty stdin" ix-annotate.sh "${_TM_EMPTY_STDIN}" 0 -
timed_case "timing/annotate mode off" ix-annotate.sh "${_STOP_FIXTURE}" 0 - IX_ANNOTATE_MODE=off
timed_case "timing/annotate full path" ix-annotate.sh "${_STOP_FIXTURE}" 0 - \
  HOME="${_tm_ann}/home" TMPDIR="${_tm_ann}" IX_LEDGER_MODE="on"
_timing_run ix-annotate.sh "${_STOP_FIXTURE}" "" HOME="${_tm_ann}/home" TMPDIR="${_tm_ann}" IX_LEDGER_MODE="on"
if printf '%s' "${_OUT}" | grep -q "AuthService"; then
  pass "timing/annotate full path emits its summary"
else
  fail "timing/annotate full path emits its summary" "output: ${_OUT:0:140}"
fi

# With IX_DEBUG_LOG unset (or empty) nothing is written anywhere.
_tm_quiet=$(mktemp -d -p "${TEST_TMPDIR}")
mkdir -p "${_tm_quiet}/home" "${_tm_quiet}/tmp"
for _tm_case in \
  "ix-briefing.sh:${_USER_PROMPT_FIXTURE}" \
  "ix-intercept.sh:${FX_IN}/grep_plain.json" \
  "ix-bash.sh:${_BASH_GREP_FIXTURE}" \
  "ix-pre-edit.sh:${FX_IN}/edit_high_risk.json" \
  "ix-dependents.sh:${_DEP_BASH_FIXTURE}" \
  "ix-ingest.sh:${_TM_EDIT_A}" \
  "ix-map.sh:${_TM_STOP_A}" \
  "ix-annotate.sh:${_STOP_FIXTURE}"; do
  for _tm_dbg in unset empty; do
    _tm_env=(-u IX_DEBUG_LOG)
    [ "${_tm_dbg}" = "empty" ] && _tm_env=(IX_DEBUG_LOG=)
    (cd "${_tm_quiet}" && env -u CLAUDE_PROJECT_DIR "${_tm_env[@]}" \
      HOME="${_tm_quiet}/home" TMPDIR="${_tm_quiet}/tmp" \
      IX_LEDGER_MODE="off" IX_ERROR_MODE="off" IX_MOCK_MAP_LOG="${_tm_quiet}/map.log" \
      IX_MOCK_MAPPED_ROOTS="${_AM_REPO_A}" PATH="${TESTS_DIR}:${PATH}" \
      bash "${HOOKS_DIR}/${_tm_case%%:*}" < "${_tm_case#*:}" >/dev/null 2>&1) || true
  done
done
sleep 0.3
_tm_found=$(grep -rl "EXIT ms=" "${_tm_quiet}" "${_AM_REPO_A}" 2>/dev/null | head -3 || true)
_tm_logs=$(find "${_tm_quiet}" "${_AM_REPO_A}" -name '*.log' ! -name 'map.log' 2>/dev/null | head -3)
if [ -n "${_tm_found}${_tm_logs}" ]; then
  fail "timing/IX_DEBUG_LOG unset writes no log" "found: ${_tm_found} ${_tm_logs}"
else
  pass "timing/IX_DEBUG_LOG unset writes no log"
fi

# macOS: bash 3.2 has no EPOCHREALTIME and BSD date prints "<secs>3N" for
# +%s%3N. The helper must still log an integer, and keep the exit code.
_tm_bsd=$(mktemp -d -p "${TEST_TMPDIR}")
mkdir -p "${_tm_bsd}/bin"
cat > "${_tm_bsd}/bin/date" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *%3N*) printf '%s3N\n' "$(command -p date +%s)" ;;
  *) command -p date "$@" ;;
esac
EOF
chmod +x "${_tm_bsd}/bin/date"
_RC=0
env IX_DEBUG_LOG="${_tm_bsd}/ix-hooks.log" PATH="${_tm_bsd}/bin:${PATH}" \
  bash -c 'unset EPOCHREALTIME; source "$1/lib/timing.sh" ix-test; exit 7' _ "${HOOKS_DIR}" \
  >/dev/null 2>&1 || _RC=$?
_line=$(cat "${_tm_bsd}/ix-hooks.log" 2>/dev/null || true)
_re='^\[[0-9T:-]+\] \[ix-test\] EXIT ms=[0-9]+ rc=7 tool=-$'
if [ "${_RC}" -ne 7 ]; then
  fail "timing/no EPOCHREALTIME, BSD date" "exit code changed: 7 -> ${_RC}"
elif ! [[ "${_line}" =~ ${_re} ]]; then
  fail "timing/no EPOCHREALTIME, BSD date" "line: ${_line}"
else
  pass "timing/no EPOCHREALTIME, BSD date"
fi

# ════════════════════════════════════════════════════════════════════════════
section "bounded logs"
# ════════════════════════════════════════════════════════════════════════════
# ledger.jsonl and errors.jsonl live in the user's home, outside the plugin and
# its state dir, and are appended to for as long as the plugin is installed.
# Each must stay under its byte cap (plus one line), keep only whole JSON lines,
# and keep the newest records. Small caps here; the default is 1 MiB.

# _bounded_check <label> <file> <cap> <appended> <newest-jq-filter>
_bounded_check() {
  local _label="$1" _file="$2" _cap="$3" _appended="$4" _newest="$5" _size _lines
  if [ ! -f "${_file}" ]; then
    fail "${_label}: file written" "missing: ${_file}"; return
  fi
  _size=$(wc -c < "${_file}" | tr -d ' ')
  _lines=$(wc -l < "${_file}" | tr -d ' ')
  # Lines in these runs are well under 1 KiB: cap + 1 KiB bounds "cap plus one line".
  if [ "${_size}" -le $(( _cap + 1024 )) ]; then
    pass "${_label}: stays under its cap after ${_appended} appends"
  else
    fail "${_label}: stays under its cap after ${_appended} appends" "size ${_size} > ${_cap} + 1024"
  fi
  if [ "${_lines}" -lt "${_appended}" ] && [ "${_lines}" -gt 0 ]; then
    pass "${_label}: trimmed, not emptied (${_lines} of ${_appended} lines kept)"
  else
    fail "${_label}: trimmed, not emptied" "${_lines} of ${_appended} lines kept"
  fi
  if jq -e . "${_file}" >/dev/null 2>&1 \
     && [ "$(jq -c . "${_file}" | wc -l | tr -d ' ')" = "${_lines}" ]; then
    pass "${_label}: every kept line is whole JSON"
  else
    fail "${_label}: every kept line is whole JSON" "$(head -c 200 "${_file}")"
  fi
  if [ "$(tail -n 1 "${_file}" | jq -r "${_newest}" 2>/dev/null)" = "${_appended}" ]; then
    pass "${_label}: newest record kept"
  else
    fail "${_label}: newest record kept" "last line: $(tail -n 1 "${_file}" | head -c 200)"
  fi
}

_bl_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
mkdir -p "${_bl_tmp}/home" "${_bl_tmp}/tmp"
# Ledger: 200 appends against a 4 KiB cap, then the Stop hook's reader still
# finds this turn's records.
_bl_turn=$(
  HOME="${_bl_tmp}/home" TMPDIR="${_bl_tmp}/tmp" IX_LEDGER_MAX_BYTES=4096 \
  INPUT='{"session_id":"bounded-ledger"}' bash -c '
    source "$1/ix-errors.sh" 2>/dev/null || true
    source "$1/ix-lib.sh"
    source "$1/ix-ledger.sh"
    ix_ledger_append UserPromptSubmit Briefing 10 "" 1 "" 0 "turn start"
    i=1
    while [ "$i" -le 199 ]; do
      ix_ledger_append PreToolUse Grep "$i" "locate,callers" 0.9 "" 3 "$i"
      i=$((i + 1))
    done
    ix_ledger_append PreToolUse Grep 201 "locate" 0.9 "" 3 "201"
    ix_ledger_last_turn | jq -r "length" 2>/dev/null
  ' _ "${HOOKS_DIR}" 2>/dev/null)
_bounded_check "ledger.jsonl" "${_bl_tmp}/home/.local/share/ix/plugin/ledger/ledger.jsonl" \
  4096 201 '.note'
if [ -n "${_bl_turn}" ] && [ "${_bl_turn}" -gt 0 ] 2>/dev/null; then
  pass "ledger.jsonl: the Stop hook still reads this session's records after a trim"
else
  fail "ledger.jsonl: the Stop hook still reads this session's records after a trim" "got '${_bl_turn}'"
fi

# Errors: 200 captures against a 4 KiB cap. ix_capture_async writes from a
# disowned background subshell; `9>&1` inside $(...) waits for it (see
# run_hook_with_error_ledger), so the appends happen one after another.
HOME="${_bl_tmp}/home" TMPDIR="${_bl_tmp}/tmp" IX_ERROR_MAX_BYTES=4096 \
IX_ERROR_MODE=local bash -c '
  source "$1/ix-errors.sh" 2>/dev/null || true
  source "$1/ix-lib.sh"
  i=1
  while [ "$i" -le 200 ]; do
    : "$(ix_capture_async ix ix-intercept "ix locate failed" "$i" "ix locate Foo" "backend unreachable" 9>&1)"
    i=$((i + 1))
  done
' _ "${HOOKS_DIR}" >/dev/null 2>&1
_bounded_check "errors.jsonl" "${_bl_tmp}/home/.local/share/ix/plugin/errors/errors.jsonl" \
  4096 200 '.exit_code'

# An unusable cap falls back to the default (1 MiB) instead of turning trimming
# off or trimming everything: a small file is left exactly as it was.
_bl_file="${_bl_tmp}/small.jsonl"
printf '{"a":1}\n{"a":2}\n' > "${_bl_file}"
_bl_out=$(TMPDIR="${_bl_tmp}/tmp" bash -c '
  source "$1/ix-errors.sh" 2>/dev/null || true
  source "$1/ix-lib.sh"
  for cap in "" 0 abc -5; do ix_trim_jsonl "$2" "$cap"; done
  cat "$2"
' _ "${HOOKS_DIR}" "${_bl_file}" 2>/dev/null)
if [ "${_bl_out}" = $'{"a":1}\n{"a":2}' ]; then
  pass "ix_trim_jsonl: an empty, zero or non-numeric cap means the default, not 'trim all'"
else
  fail "ix_trim_jsonl: an empty, zero or non-numeric cap means the default, not 'trim all'" "got: ${_bl_out}"
fi

# With no cap set, the default is 1 MiB: a 1.2 MB log comes back under it.
_bl_big="${_bl_tmp}/big.jsonl"
awk 'BEGIN { for (i = 1; i <= 12000; i++) printf "{\"n\":%d,\"pad\":\"%080d\"}\n", i, 0 }' > "${_bl_big}"
TMPDIR="${_bl_tmp}/tmp" bash -c '
  source "$1/ix-errors.sh" 2>/dev/null || true
  source "$1/ix-lib.sh"
  ix_trim_jsonl "$2"
' _ "${HOOKS_DIR}" "${_bl_big}" 2>/dev/null
_bl_size=$(wc -c < "${_bl_big}" | tr -d ' ')
if [ "${_bl_size}" -le 1048576 ] && [ "${_bl_size}" -ge 400000 ] \
   && [ "$(tail -n 1 "${_bl_big}" | jq -r .n 2>/dev/null)" = "12000" ]; then
  pass "ix_trim_jsonl: default cap is 1 MiB (1.2 MB -> ${_bl_size} bytes, newest kept)"
else
  fail "ix_trim_jsonl: default cap is 1 MiB" "size ${_bl_size}, last: $(tail -n 1 "${_bl_big}")"
fi

# ═════════════════════════════════════════════════════════════════════════════
# ix-test-output.sh and ix-stop.sh — hooks behind `ix capabilities`
#
# Both wrap an `ix hook` subcommand no released CLI has yet. Each asks
# `ix capabilities --format json` once per session (lib/capabilities.sh): a CLI
# that lists the hook gets it, one that doesn't (or has no `ix capabilities`,
# or no ix at all) gets silence, and after the first call no process at all.
# ═════════════════════════════════════════════════════════════════════════════
section "hooks behind ix capabilities"

# A jq that logs itself next to the mock's ix calls, first on PATH.
_NH_BIN=$(mktemp -d -p "${TEST_TMPDIR}")
printf '#!/usr/bin/env bash\nprintf "jq %%s\\n" "$*" >> "${IX_MOCK_CALL_LOG:-/dev/null}"\nexec "%s" "$@"\n' \
  "$(command -v jq)" > "${_NH_BIN}/jq"
chmod +x "${_NH_BIN}/jq"

# A long failing test run (6,000 chars of output) and a short one.
_NH_LONG=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq -cn --arg out "$(printf 'FAIL src/auth.test.ts > login > rejects an expired token\n'; for _i in $(seq 1 120); do printf '    at node_modules/vitest/dist/runner.js:%d:7\n' "${_i}"; done)" \
  '{session_id:"s-nh", hook_event_name:"PostToolUse", cwd:"/repo", tool_name:"Bash",
    tool_input:{command:"npx vitest run"}, tool_response:{stdout:$out, stderr:"", interrupted:false, isImage:false}}' \
  > "${_NH_LONG}"
_NH_SHORT=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"s-nh","hook_event_name":"PostToolUse","cwd":"/repo","tool_name":"Bash","tool_input":{"command":"npx vitest run"},"tool_response":{"stdout":"Tests  3 passed (3)\\n","stderr":""}}' \
  > "${_NH_SHORT}"
_NH_STOP=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"s-nh-stop","cwd":"/repo","hook_event_name":"Stop","stop_hook_active":false}' > "${_NH_STOP}"
_NH_STOP_ACTIVE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"s-nh-stop","cwd":"/repo","hook_event_name":"Stop","stop_hook_active": true}' > "${_NH_STOP_ACTIVE}"

# nh_run <hook.sh> <fixture> <state dir> [KEY=VAL ...] — run_hook in a state
# dir kept across calls (one session), with ix and jq calls logged to
# <state>/calls.log (emptied first).
nh_run() {
  local _hook="$1" _fx="$2" _state="$3"; shift 3
  : > "${_state}/calls.log"
  PATH="${_NH_BIN}:${PATH}" run_hook "${_hook}" "${_fx}" \
    TMPDIR="${_state}" IX_MOCK_CALL_LOG="${_state}/calls.log" "$@"
}
# nh_calls <state> — the run's ix and jq calls, `;`-joined.
nh_calls() { tr '\n' ';' < "$1/calls.log"; }
# nh_expect_no_process <name> <state> — no ix and no jq call this run.
nh_expect_no_process() {
  if [ -s "$2/calls.log" ]; then fail "$1" "calls: $(nh_calls "$2")"; else pass "$1"; fi
}
# nh_expect_out <name> <fixture file> — stdout is exactly the fixture's JSON.
nh_expect_out() {
  if [ "${_RC}" -eq 0 ] && [ -n "${_OUT}" ] \
      && [ "$(printf '%s' "${_OUT}" | jq -cS . 2>/dev/null)" = "$(jq -cS . "$2")" ]; then
    pass "$1"
  else
    fail "$1" "rc=${_RC} out=${_OUT:0:160}"
  fi
}
# nh_no_ix <hook.sh> <fixture> [KEY=VAL ...] — no ix anywhere on PATH.
nh_no_ix() {
  local _hook="$1" _fx="$2"; shift 2
  local _t; _t=$(mktemp -d -p "${TEST_TMPDIR}")
  _RC=0
  _OUT=$(env TMPDIR="${_t}" IX_LEDGER_MODE="off" IX_ERROR_MODE="off" IX_MOCK_CALL_LOG="${_t}/calls.log" \
    "$@" PATH="${_NH_BIN}:${_NO_IX_PATH}" bash "${HOOKS_DIR}/${_hook}" < "${_fx}" 2>/dev/null) || _RC=$?
  _NH_NO_IX_CALLS=$(cat "${_t}/calls.log" 2>/dev/null || true)
}

# ── ix-test-output.sh ────────────────────────────────────────────────────────
_ST=$(mktemp -d -p "${TEST_TMPDIR}")
_NH_STDIN="${_ST}/stdin.log"
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_HOOK_STDIN_LOG="${_NH_STDIN}"
nh_expect_out "test-output/capability present: Ix's replacement is passed through" "${FX_IX}/hook_test_output.json"
if [ "$(jq -cS . "${_NH_STDIN}" 2>/dev/null)" = "$(jq -cS . "${_NH_LONG}")" ]; then
  pass "test-output/the hook input reaches ix hook unchanged"
else
  fail "test-output/the hook input reaches ix hook unchanged" "got: $(head -c 160 "${_NH_STDIN}")"
fi
if grep -qx 'capabilities --format json' "${_ST}/calls.log" && grep -qx 'hook claude-test-output' "${_ST}/calls.log"; then
  pass "test-output/capability present: first call asks ix capabilities, then ix hook"
else
  fail "test-output/capability present: first call asks ix capabilities, then ix hook" "calls: $(nh_calls "${_ST}")"
fi
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}"
nh_expect_out "test-output/capability present: second call replaces again" "${FX_IX}/hook_test_output.json"
if grep -q '^capabilities' "${_ST}/calls.log"; then
  fail "test-output/capability present: cached for the session" "calls: $(nh_calls "${_ST}")"
else
  pass "test-output/capability present: cached for the session"
fi
nh_run ix-test-output.sh "${_NH_SHORT}" "${_ST}"
assert_empty "test-output/short output: nothing"
nh_expect_no_process "test-output/short output: no ix, no jq" "${_ST}"

# A CLI that lists other hooks only.
_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_CAP_HOOKS="claude-post-edit auto-map"
assert_empty "test-output/capability absent: nothing"
if grep -q '^hook' "${_ST}/calls.log"; then
  fail "test-output/capability absent: ix hook never runs" "calls: $(nh_calls "${_ST}")"
else
  pass "test-output/capability absent: ix hook never runs"
fi
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_CAP_HOOKS="claude-post-edit auto-map"
assert_empty "test-output/capability absent, second call: nothing"
nh_expect_no_process "test-output/capability absent, second call: no ix, no jq" "${_ST}"

# Every released CLI: no `ix capabilities` at all.
_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_NO_CAPABILITIES=1
assert_empty "test-output/no ix capabilities (released CLI): nothing"
if [ "$(grep -c '^capabilities --format json$' "${_ST}/calls.log")" = "1" ] && ! grep -q '^hook' "${_ST}/calls.log"; then
  pass "test-output/no ix capabilities: one probe, no ix hook"
else
  fail "test-output/no ix capabilities: one probe, no ix hook" "calls: $(nh_calls "${_ST}")"
fi
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_NO_CAPABILITIES=1
assert_empty "test-output/no ix capabilities, second call: nothing"
nh_expect_no_process "test-output/no ix capabilities, second call: no ix, no jq" "${_ST}"

_ST=$(mktemp -d -p "${TEST_TMPDIR}")
_NH_CAPS2=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"schema":"ix-capabilities/2","hooks":["claude-test-output","claude-stop"]}\n' > "${_NH_CAPS2}"
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_CAPABILITIES_FILE="${_NH_CAPS2}"
assert_empty "test-output/unknown capabilities schema: nothing"

nh_no_ix ix-test-output.sh "${_NH_LONG}"
assert_empty "test-output/ix missing: nothing"
if [ -z "${_NH_NO_IX_CALLS}" ]; then pass "test-output/ix missing: no jq"; else fail "test-output/ix missing: no jq" "${_NH_NO_IX_CALLS}"; fi
nh_no_ix ix-test-output.sh "${_NH_LONG}" IX_CLAUDE_HINTS=on
assert_empty "test-output/ix missing: no notice even with IX_CLAUDE_HINTS=on"

# What Ix prints is passed on only as a shorter PostToolUse replacement.
_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_TEST_OUTPUT_FILE=/dev/null
assert_empty "test-output/Ix prints nothing: nothing"
_NH_LONGER=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq -cn --arg s "$(head -c 7000 /dev/zero | tr '\0' x)" \
  '{hookSpecificOutput:{hookEventName:"PostToolUse",updatedToolOutput:{stdout:$s,stderr:"",interrupted:false,isImage:false}}}' \
  > "${_NH_LONGER}"
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_TEST_OUTPUT_FILE="${_NH_LONGER}"
assert_empty "test-output/a replacement longer than the output: nothing"
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_TEST_OUTPUT_FILE="${FX_IX}/hook_post_edit.json"
assert_empty "test-output/an answer that is not a replacement: nothing"
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_TEST_OUTPUT_FILE="${FX_IX}/context_lean.txt"
assert_empty "test-output/non-JSON answer: nothing"
nh_run ix-test-output.sh "${_NH_LONG}" "${_ST}" IX_MOCK_NO_HOOK=1
assert_empty "test-output/ix hook fails: nothing"

# Ix's own switches.
off_case "test-output/IX_TEST_OUTPUT=off: no process" ix-test-output.sh "${_NH_LONG}" IX_TEST_OUTPUT=off
_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-test-output.sh "${_NH_SHORT}" "${_ST}" IX_TEST_OUTPUT_MIN_CHARS=10 IX_MOCK_HOOK_ENV_LOG="${_ST}/env.log"
if grep -q '^claude-test-output .*IX_TEST_OUTPUT_MIN_CHARS=10$' "${_ST}/env.log" 2>/dev/null; then
  pass "test-output/IX_TEST_OUTPUT_MIN_CHARS lowers the cut and reaches ix"
else
  fail "test-output/IX_TEST_OUTPUT_MIN_CHARS lowers the cut and reaches ix" "env log: $(cat "${_ST}/env.log" 2>/dev/null)"
fi

# ── ix-stop.sh ───────────────────────────────────────────────────────────────
off_case "stop/off by default: no process" ix-stop.sh "${_NH_STOP}"
off_case "stop/IX_STOP_MODE=off: no process" ix-stop.sh "${_NH_STOP}" IX_STOP_MODE=off
off_case "stop/an unknown IX_STOP_MODE is off" ix-stop.sh "${_NH_STOP}" IX_STOP_MODE=on

_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=block IX_MOCK_HOOK_ENV_LOG="${_ST}/env.log"
nh_expect_out "stop/block: Ix's block is passed through" "${FX_IX}/hook_stop_block.json"
if grep -q '^claude-stop .*IX_STOP_MODE=block ' "${_ST}/env.log" 2>/dev/null; then
  pass "stop/IX_STOP_MODE reaches ix hook"
else
  fail "stop/IX_STOP_MODE reaches ix hook" "env log: $(cat "${_ST}/env.log" 2>/dev/null)"
fi
# Block cap: at most two answers per session; the third Stop starts no ix.
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=block
nh_expect_out "stop/block cap: second block in the session" "${FX_IX}/hook_stop_block.json"
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=block
assert_empty "stop/block cap: no third block in the session"
if grep -q '^hook\|^capabilities' "${_ST}/calls.log"; then
  fail "stop/block cap: the third Stop runs no ix" "calls: $(nh_calls "${_ST}")"
else
  pass "stop/block cap: the third Stop runs no ix"
fi
_NH_STOP_OTHER=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"s-nh-other","cwd":"/repo","hook_event_name":"Stop","stop_hook_active":false}' > "${_NH_STOP_OTHER}"
nh_run ix-stop.sh "${_NH_STOP_OTHER}" "${_ST}" IX_STOP_MODE=block
nh_expect_out "stop/block cap: another session is not capped" "${FX_IX}/hook_stop_block.json"

_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-stop.sh "${_NH_STOP_ACTIVE}" "${_ST}" IX_STOP_MODE=block
assert_empty "stop/stop_hook_active: nothing"
nh_expect_no_process "stop/stop_hook_active: no ix, no jq" "${_ST}"

_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=context IX_MOCK_STOP_FILE="${FX_IX}/hook_stop_context.json"
nh_expect_out "stop/context: Ix's Stop context is passed through" "${FX_IX}/hook_stop_context.json"
nh_run ix-stop.sh "${_NH_STOP_OTHER}" "${_ST}" IX_STOP_MODE=block IX_MOCK_STOP_FILE="${FX_IX}/hook_stop_context.json"
assert_empty "stop/an answer for the other mode: nothing"
_NH_STOP_LONG=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
jq -cn --arg r "$(head -c 2401 /dev/zero | tr '\0' x)" '{decision:"block", reason:$r}' > "${_NH_STOP_LONG}"
nh_run ix-stop.sh "${_NH_STOP_OTHER}" "${_ST}" IX_STOP_MODE=block IX_MOCK_STOP_FILE="${_NH_STOP_LONG}"
assert_empty "stop/a reason over 2400 chars: nothing"
nh_run ix-stop.sh "${_NH_STOP_OTHER}" "${_ST}" IX_STOP_MODE=block IX_MOCK_STOP_FILE=/dev/null
assert_empty "stop/nothing unresolved: nothing"
nh_run ix-stop.sh "${_NH_STOP_OTHER}" "${_ST}" IX_STOP_MODE=block
nh_expect_out "stop/silent answers do not count toward the cap" "${FX_IX}/hook_stop_block.json"

_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=block IX_MOCK_CAP_HOOKS="claude-post-edit auto-map"
assert_empty "stop/capability absent: nothing"
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=block IX_MOCK_CAP_HOOKS="claude-post-edit auto-map"
nh_expect_no_process "stop/capability absent, second Stop: no ix, no jq" "${_ST}"
_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=block IX_MOCK_NO_CAPABILITIES=1
assert_empty "stop/no ix capabilities (released CLI): nothing"
nh_run ix-stop.sh "${_NH_STOP}" "${_ST}" IX_STOP_MODE=block IX_MOCK_NO_CAPABILITIES=1
nh_expect_no_process "stop/no ix capabilities, second Stop: no ix, no jq" "${_ST}"
nh_no_ix ix-stop.sh "${_NH_STOP}" IX_STOP_MODE=block IX_CLAUDE_HINTS=on
assert_empty "stop/ix missing: nothing"
if [ -z "${_NH_NO_IX_CALLS}" ]; then pass "stop/ix missing: no jq"; else fail "stop/ix missing: no jq" "${_NH_NO_IX_CALLS}"; fi

# ── ix-dependents.sh: Ix's post-edit switches reach `ix hook` unchanged ──────
_ST=$(mktemp -d -p "${TEST_TMPDIR}")
nh_run ix-dependents.sh "${_DEP_BASH_FIXTURE}" "${_ST}" IX_HOOK_REPORT=all IX_HOOK_TESTS=off \
  IX_MOCK_HOOK_ENV_LOG="${_ST}/env.log"
if grep -q '^claude-post-edit IX_HOOK_REPORT=all IX_HOOK_TESTS=off ' "${_ST}/env.log" 2>/dev/null; then
  pass "dependents/IX_HOOK_REPORT and IX_HOOK_TESTS reach ix hook claude-post-edit"
else
  fail "dependents/IX_HOOK_REPORT and IX_HOOK_TESTS reach ix hook claude-post-edit" "env log: $(cat "${_ST}/env.log" 2>/dev/null)"
fi

# ═════════════════════════════════════════════════════════════════════════════
# A slow ix never outlasts a hook (#61)
# ═════════════════════════════════════════════════════════════════════════════
# When an ix call overran, Claude Code killed the hook at its hooks.json
# timeout: the tool call or prompt waited the full 10 or 15 seconds and
# whatever the hook had already found was lost. Every ix call goes through
# ix_run_bounded, and the briefing hook shares one budget across its calls.
section "slow ix: every hook exits before its timeout"

# Static: no hook starts an ix lookup except through ix_run_bounded. Lines
# continued with a backslash are joined first, so `ix_run_bounded N \` over
# `ix status ...` reads as one command. Comment lines are skipped; `ix map` is
# the detached refresh and is not a lookup.
_unbounded=$(awk '{ if (buf == "") start = FNR
                    if (sub(/\\$/, "")) { buf = buf $0 " "; next }
                    print FILENAME ":" start ":" buf $0; buf = "" }' \
    "${HOOKS_DIR}"/*.sh "${HOOKS_DIR}"/lib/*.sh 2>/dev/null \
  | grep -E '(^[^:]+:[0-9]+:|\$\(|\||&&|;|\bthen|\belse|\bdo)[[:space:]]*(cd [^&]*&&[[:space:]]*)?ix (text|locate|impact|inventory|briefing|callers|context|status|hook|overview)\b' \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
if [ -n "${_unbounded}" ]; then
  fail "slow/every ix lookup goes through ix_run_bounded" "$(printf '%s' "${_unbounded}" | tr '\n' ';')"
else
  pass "slow/every ix lookup goes through ix_run_bounded"
fi

if command -v timeout >/dev/null 2>&1 || command -v gtimeout >/dev/null 2>&1; then
  # The shared budget: a spent budget runs nothing, and a short one cuts a
  # longer per-call bound down to what is left.
  _bud_tmp=$(mktemp -d -p "${TEST_TMPDIR}")
  _OUT=$(env TMPDIR="${_bud_tmp}" IX_ERROR_MODE="off" IX_MOCK_CALL_LOG="${_bud_tmp}/calls" \
    IX_MOCK_SLEEP=5 PATH="${TESTS_DIR}:${PATH}" \
    bash -c '
      source "$1/lib/index.sh"
      ix_budget_start 0
      _rc=0; ix_run_bounded 5 ix text foo >/dev/null 2>&1 || _rc=$?
      printf "%s\n" "${_rc}"
      ix_budget_start 1
      _t0=$SECONDS
      _rc=0; ix_run_bounded 10 ix text foo >/dev/null 2>&1 || _rc=$?
      printf "%s %s\n" "${_rc}" "$(( SECONDS - _t0 ))"
    ' _ "${HOOKS_DIR}" 2>/dev/null) || true
  _bud_spent=$(printf '%s\n' "${_OUT}" | sed -n '1p')
  _bud_short=$(printf '%s\n' "${_OUT}" | sed -n '2p')
  _bud_calls=$(wc -l < "${_bud_tmp}/calls" 2>/dev/null | tr -d ' ' || echo 0)
  if [ "${_bud_spent}" = "124" ] && [ "${_bud_calls:-0}" -le 1 ]; then
    pass "slow/a spent budget runs no ix call"
  else
    fail "slow/a spent budget runs no ix call" "rc=${_bud_spent}, ix calls=${_bud_calls}"
  fi
  if [ "${_bud_short%% *}" = "124" ] && [ "${_bud_short##* }" -le 2 ]; then
    pass "slow/the budget caps a longer per-call bound"
  else
    fail "slow/the budget caps a longer per-call bound" "expected '124 <=2', got '${_bud_short}'"
  fi

  # hooks.json timeout for a hook script.
  _hook_timeout() {
    jq -r --arg h "/hooks/$1" \
      '[.hooks[][] | .hooks[] | select(.command | endswith($h)) | .timeout] | max' \
      "${HOOKS_DIR}/hooks.json"
  }

  # Each case runs its hook against an ix that takes longer than any hook's
  # timeout, all at once, so the section costs the slowest case and not the sum.
  _slow_dir=$(mktemp -d -p "${TEST_TMPDIR}")
  _slow_pids=()
  _slow_names=()
  # slow_case <name> <hook.sh> <input> [KEY=VAL ...]
  slow_case() {
    local _name="$1" _hook="$2" _input="$3"; shift 3
    local _t="${_slow_dir}/${_name}"
    mkdir -p "${_t}/tmp"
    (
      _s=$SECONDS
      _rc=0
      env TMPDIR="${_t}/tmp" IX_LEDGER_MODE="off" IX_INGEST_INJECT="off" IX_ERROR_MODE="off" \
        IX_MOCK_SLEEP=20 IX_MOCK_CALL_LOG="${_t}/calls" "$@" PATH="${TESTS_DIR}:${PATH}" \
        bash "${HOOKS_DIR}/${_hook}" < "${_input}" > "${_t}/out" 2>/dev/null || _rc=$?
      printf '%s %s %s\n' "$(( SECONDS - _s ))" "${_rc}" "${_hook}" > "${_t}/result"
    ) &
    _slow_pids+=("$!")
    _slow_names+=("${_name}")
  }
  # A state dir where the Pro probe has already answered "Pro" in this health
  # window, so the hook goes straight to `ix briefing`.
  _seed_pro() {
    local _d="${_slow_dir}/$1/tmp/ix-plugin-cache-$(id -u)" _ts
    mkdir -p "${_d}"; chmod 700 "${_d}"
    _ts=$(date +%s)
    echo "${_ts}" > "${_d}/healthy"; echo 1 > "${_d}/pro"; echo "${_ts}" > "${_d}/pro.ts"
  }

  _seed_pro briefing-pro-all-slow
  _seed_pro briefing-pro-briefing-slow
  _seed_pro briefing-small-budget
  slow_case briefing-all-slow          ix-briefing.sh   "${_START_FIXTURE}"
  slow_case briefing-pro-all-slow      ix-briefing.sh   "${_START_FIXTURE}"
  slow_case briefing-pro-briefing-slow ix-briefing.sh   "${_START_FIXTURE}" IX_MOCK_SLEEP_ON="briefing"
  slow_case briefing-small-budget      ix-briefing.sh   "${_START_FIXTURE}" IX_BRIEFING_BUDGET=3
  slow_case grep-all-slow              ix-intercept.sh  "${FX_IN}/grep_plain.json"
  slow_case grep-text-callers-slow     ix-intercept.sh  "${FX_IN}/grep_plain.json" IX_MOCK_SLEEP_ON="text callers"
  slow_case glob-slow                  ix-intercept.sh  "${FX_IN}/glob_path.json"
  slow_case bash-callers-slow          ix-bash.sh       "${_BASH_GREP_FIXTURE}" IX_MOCK_SLEEP_ON="callers"
  slow_case pre-edit-slow              ix-pre-edit.sh   "${FX_IN}/edit_high_risk.json"
  slow_case dependents-slow            ix-dependents.sh "${_DEP_BASH_FIXTURE}"
  slow_case test-output-slow           ix-test-output.sh "${_NH_LONG}"
  slow_case test-output-hook-slow      ix-test-output.sh "${_NH_LONG}" IX_MOCK_SLEEP_ON="hook"
  slow_case stop-slow                  ix-stop.sh       "${_NH_STOP}" IX_STOP_MODE=block
  for _p in "${_slow_pids[@]}"; do wait "${_p}" 2>/dev/null || true; done

  for _name in "${_slow_names[@]}"; do
    read -r _el _rc _hk < "${_slow_dir}/${_name}/result" 2>/dev/null || { _el=99; _rc=?; _hk=?; }
    _lim=$(_hook_timeout "${_hk}")
    if [ "${_rc}" != "0" ]; then
      fail "slow/${_name} exits 0" "rc=${_rc}"
    elif [ "${_el}" -ge "${_lim:-0}" ]; then
      fail "slow/${_name} finishes inside its ${_lim}s timeout" "took ${_el}s"
    else
      pass "slow/${_name} finishes inside its ${_lim}s timeout (${_el}s)"
    fi
  done

  # What the hook found before the slow call is still delivered.
  if grep -q "Starting points" "${_slow_dir}/briefing-pro-briefing-slow/out" 2>/dev/null; then
    pass "slow/a briefing that times out still delivers the starting points"
  else
    fail "slow/a briefing that times out still delivers the starting points" \
      "got: $(head -c 160 "${_slow_dir}/briefing-pro-briefing-slow/out" 2>/dev/null)"
  fi
  # The start points spend the whole 3s budget, so `ix briefing` never runs.
  if grep -q '^briefing' "${_slow_dir}/briefing-small-budget/calls" 2>/dev/null; then
    fail "slow/a spent briefing budget skips ix briefing" "calls: $(tr '\n' ';' < "${_slow_dir}/briefing-small-budget/calls")"
  else
    pass "slow/a spent briefing budget skips ix briefing"
  fi
fi

# ═════════════════════════════════════════════════════════════════════════════
# Repo docs: what ships with the plugin, and what it claims exists
# ═════════════════════════════════════════════════════════════════════════════
# Everything in the repo root is installed with the plugin. The root keeps one
# user document (README.md), one contributor document (CLAUDE.md) and the
# changelog; a design note or task breakdown there ships to every user and
# drifts from the hooks. And no current document may name an IX_* switch or a
# hook script the code does not have. CHANGELOG.md is history: it may name
# what was removed, and switches the Ix CLI itself reads.
section "Repo docs"

_REPO_DIR="$(cd "${TESTS_DIR}/.." && pwd)"

# The docs the repo ships: in a git checkout, every *.md git knows about or
# would add (tracked, plus untracked files .gitignore does not exclude), so a
# contributor's ignored local notes (DESIGN.md, HANDOFF.md, ...) never fail
# the suite; outside git, every *.md on disk. Prints repo-relative paths,
# NUL-separated, skipping .git and paths deleted from the working tree.
_list_md_files() {
  local _dir="$1" _f
  if git -C "${_dir}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    while IFS= read -r -d '' _f; do
      case "${_f}" in *.[mM][dD]) ;; *) continue ;; esac
      [ -f "${_dir}/${_f}" ] && printf '%s\0' "${_f}"
    done < <(git -C "${_dir}" ls-files -z --cached --others --exclude-standard)
  else
    (cd "${_dir}" && find . -path ./.git -prune -o -type f -iname '*.md' -print0) \
      | while IFS= read -r -d '' _f; do printf '%s\0' "${_f#./}"; done
  fi
}

_root_docs=$(_list_md_files "${_REPO_DIR}" | tr '\0' '\n' | grep -v / | LC_ALL=C sort -u | tr '\n' ' ')
if [ "${_root_docs}" = "CHANGELOG.md CLAUDE.md README.md " ]; then
  pass "docs/root holds README.md, CLAUDE.md and CHANGELOG.md only"
else
  fail "docs/root holds README.md, CLAUDE.md and CHANGELOG.md only" "found: ${_root_docs}"
fi

# Current docs: every shipped *.md, minus the changelog.
_doc_files=()
while IFS= read -r -d '' _f; do
  [ "${_f}" = "CHANGELOG.md" ] && continue
  _doc_files+=("${_REPO_DIR}/${_f}")
done < <(_list_md_files "${_REPO_DIR}")
# Where a switch can really live: the hook code (tests/test_hooks.sh still
# sets a few switches no hook reads any more, so it does not count), or, for
# the IX_MOCK_* knobs, the ix stub.
_code_files=()
while IFS= read -r -d '' _f; do
  _code_files+=("${_f}")
done < <(find "${HOOKS_DIR}" -type f ! -name '*.md' -print0)

_missing_vars=""
for _v in $(grep -ohE '\bIX_[A-Z0-9_]+' "${_doc_files[@]}" 2>/dev/null | sort -u); do
  case "${_v}" in
    IX_MOCK_*) grep -qw -- "${_v}" "${TESTS_DIR}/mock-ix.sh" ;;
    *) grep -qw -- "${_v}" "${_code_files[@]}" ;;
  esac 2>/dev/null || _missing_vars="${_missing_vars} ${_v}"
done
if [ -z "${_missing_vars}" ]; then
  pass "docs/every IX_* variable a doc names exists in the hooks"
else
  fail "docs/every IX_* variable a doc names exists in the hooks" "missing:${_missing_vars}"
fi

_missing_hooks=""
for _h in $(grep -ohE '\bix-[a-z0-9-]+\.sh\b' "${_doc_files[@]}" 2>/dev/null | sort -u); do
  [ -f "${_REPO_DIR}/hooks/${_h}" ] || [ -f "${_REPO_DIR}/tests/${_h}" ] \
    || _missing_hooks="${_missing_hooks} ${_h}"
done
if [ -z "${_missing_hooks}" ]; then
  pass "docs/every ix-*.sh a doc names exists"
else
  fail "docs/every ix-*.sh a doc names exists" "missing:${_missing_hooks}"
fi

# Every relative Markdown link under skills/ resolves, and every `/ix-<name>`
# slash command a doc names is a skill the plugin ships (#63: skills sent the
# model to an `/ix-help` that did not exist).
_broken_links=""
while IFS= read -r -d '' _f; do
  _dir=$(dirname "${_f}")
  for _target in $(grep -oE '\]\([^)[:space:]]+\)' "${_f}" | sed -E 's/^\]\(//; s/\)$//'); do
    case "${_target}" in
      http://*|https://*|mailto:*|\#*) continue ;;
    esac
    _path="${_target%%#*}"
    [ -e "${_dir}/${_path}" ] || _broken_links="${_broken_links} ${_f#"${_REPO_DIR}/"}->${_target}"
  done
done < <(find "${_REPO_DIR}/skills" -name '*.md' -print0)
if [ -z "${_broken_links}" ]; then
  pass "docs/every relative link under skills/ resolves"
else
  fail "docs/every relative link under skills/ resolves" "broken:${_broken_links}"
fi

_missing_skills=""
for _s in $(grep -rhoE '`/ix-[a-z0-9-]+' "${_REPO_DIR}/skills" "${_REPO_DIR}/README.md" "${_REPO_DIR}/CLAUDE.md" 2>/dev/null \
    | sed 's/^`\///' | sort -u); do
  [ -f "${_REPO_DIR}/skills/${_s}/SKILL.md" ] || _missing_skills="${_missing_skills} /${_s}"
done
if [ -z "${_missing_skills}" ]; then
  pass "docs/every /ix-* slash command a doc names is a shipped skill"
else
  fail "docs/every /ix-* slash command a doc names is a shipped skill" "missing:${_missing_skills}"
fi

# _list_md_files: ignored local notes are skipped in git, found outside it.
_LMD=$(mktemp -d -p "${TEST_TMPDIR}")
mkdir -p "${_LMD}/repo/docs" "${_LMD}/plain"
(
  cd "${_LMD}/repo" && git init -q . \
    && printf 'DESIGN.md\n' > .gitignore \
    && printf 'IX_SOMETHING_OLD\n' > DESIGN.md \
    && : > README.md && : > docs/guide.md && : > NEW.md \
    && git add README.md docs/guide.md .gitignore
)
_lmd_git=$(_list_md_files "${_LMD}/repo" | tr '\0' '\n' | LC_ALL=C sort | tr '\n' ' ')
if [ "${_lmd_git}" = "NEW.md README.md docs/guide.md " ]; then
  pass "docs/doc listing skips gitignored notes, keeps tracked and new docs"
else
  fail "docs/doc listing skips gitignored notes, keeps tracked and new docs" "got: ${_lmd_git}"
fi
: > "${_LMD}/plain/README.md"; : > "${_LMD}/plain/DESIGN.md"
_lmd_plain=$(_list_md_files "${_LMD}/plain" | tr '\0' '\n' | LC_ALL=C sort | tr '\n' ' ')
if [ "${_lmd_plain}" = "DESIGN.md README.md " ]; then
  pass "docs/doc listing falls back to every *.md outside git"
else
  fail "docs/doc listing falls back to every *.md outside git" "got: ${_lmd_plain}"
fi

# Every hook hooks.json registers is named in README.md's hook table.
_unlisted=""
for _h in $(jq -r '.. | .command? // empty' "${HOOKS_DIR}/hooks.json" | sed 's|.*/||' | sort -u); do
  grep -q -- "\`${_h}\`" "${_REPO_DIR}/README.md" || _unlisted="${_unlisted} ${_h}"
done
if [ -z "${_unlisted}" ]; then
  pass "docs/README.md names every hook hooks.json registers"
else
  fail "docs/README.md names every hook hooks.json registers" "unlisted:${_unlisted}"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Zero prefix by default (CLAUDE.md, "Output contract")
#
# With every IX_* switch unset and an ix that has rich answers for everything,
# a default install prints nothing to the model except the session's first
# starting points, when Ix trusts some. A hook that is off starts no process.
# ═════════════════════════════════════════════════════════════════════════════
section "zero prefix by default"
_switches_default

_ZP_STOP_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"zp-stop","cwd":"/nonexistent-zp-repo","hook_event_name":"Stop","stop_hook_active":false}' \
  > "${_ZP_STOP_FIXTURE}"

# Every registered hook is covered here: a new registration fails this check
# until it gets a default-silence case below.
_ZP_COVERED=" ix-briefing.sh ix-ingest.sh ix-dependents.sh ix-test-output.sh ix-annotate.sh ix-map.sh ix-stop.sh "
_zp_uncovered=""
for _h in $(jq -r '.. | .command? // empty' "${HOOKS_DIR}/hooks.json" | sed 's|.*/||' | sort -u); do
  case "${_ZP_COVERED}" in *" ${_h} "*) ;; *) _zp_uncovered="${_zp_uncovered} ${_h}" ;; esac
done
if [ -z "${_zp_uncovered}" ]; then
  pass "zero/every registered hook has a default-silence case"
else
  fail "zero/every registered hook has a default-silence case" "uncovered:${_zp_uncovered}"
fi

# Default silence, every registered hook, rich mock answers (Pro briefing with
# goals, trusted start points, callers, impact).
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing.txt"
assert_empty "zero/ix-briefing.sh: short prompt, Pro briefing on record: nothing"
run_hook ix-ingest.sh "${FX_IN}/edit_high_risk.json"
assert_empty "zero/ix-ingest.sh: Edit: nothing"
run_hook ix-ingest.sh "${FX_IN}/write_new_file.json"
assert_empty "zero/ix-ingest.sh: Write: nothing"
run_hook ix-dependents.sh "${FX_IN}/edit_high_risk.json"
assert_empty "zero/ix-dependents.sh: Edit: nothing"
run_hook ix-dependents.sh "${_DEP_BASH_FIXTURE}"
assert_empty "zero/ix-dependents.sh: Bash edit: nothing"
run_hook ix-annotate.sh "${_ZP_STOP_FIXTURE}"
assert_empty "zero/ix-annotate.sh: Stop: nothing"
run_hook ix-map.sh "${_ZP_STOP_FIXTURE}"
assert_empty "zero/ix-map.sh: Stop: nothing"
run_hook ix-test-output.sh "${_DEP_BASH_FIXTURE}"
assert_empty "zero/ix-test-output.sh: Bash with short output: nothing"
run_hook ix-stop.sh "${_ZP_STOP_FIXTURE}"
assert_empty "zero/ix-stop.sh: Stop: nothing"

# The one default-on output: starting points on the session's first task-sized
# prompt, alone -- no session briefing, no attribution instruction -- and
# nothing on the prompts after it.
_ZP_START_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"zp-start","prompt":"AuthService.login rejects valid tokens after the session refresh; fix it so refreshed sessions can log in"}' \
  > "${_ZP_START_FIXTURE}"
_ZP_STATE=$(mktemp -d -p "${TEST_TMPDIR}")
zp_prompt() {
  local _fx="$1"; shift
  _RC=0
  _OUT=$(env TMPDIR="${_ZP_STATE}" IX_HEALTH_CACHE="${_ZP_STATE}/ix-healthy" \
    IX_LEDGER_MODE="off" IX_ERROR_MODE="off" "$@" PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-briefing.sh" < "${_fx}" 2>/dev/null) || _RC=$?
  _HOOK_EVENT="UserPromptSubmit"
  check_host_schema "ix-briefing.sh zero prefix${*:+ $*}"
}
zp_prompt "${_ZP_START_FIXTURE}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing.txt"
assert_additional_context "zero/first task prompt: starting points" "[ix] Starting points for this task"
_zp_ctx=$(printf '%s' "${_OUT}" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)
if [[ "${_zp_ctx}" == *"Session briefing"* ]] || [[ "${_zp_ctx}" == *"[ix meta]"* ]]; then
  fail "zero/first task prompt: starting points only" "got: ${_zp_ctx:0:200}"
else
  pass "zero/first task prompt: starting points only"
fi
for _n in 2 3; do
  zp_prompt "${_ZP_START_FIXTURE}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing.txt"
  assert_empty "zero/prompt ${_n} of the session: nothing"
done

# No attribution by default: three prompts in one session with no [ix] output
# print nothing (each used to carry the attribution instruction).
for _n in 1 2 3; do
  zp_prompt "${_USER_PROMPT_FIXTURE}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing.txt"
  assert_empty "zero/no attribution instruction by default (prompt ${_n})"
done

# Not confident, failed, slow or not an answer: silent.
_ZP_NC=0
zp_case() {
  local _name="$1"; shift
  _ZP_NC=$(( _ZP_NC + 1 ))
  local _fx; _fx=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
  printf '{"session_id":"zp-nc-%s","prompt":"AuthService.login rejects valid tokens after the session refresh; fix it so refreshed sessions can log in"}' \
    "${_ZP_NC}" > "${_fx}"
  run_hook ix-briefing.sh "${_fx}" "$@"
  assert_empty "zero/${_name}"
}
zp_case "Ix trusts no starting point: nothing" IX_MOCK_CONTEXT_FILE="${FX_IX}/context_lean_none.txt"
zp_case "ix fails: nothing" IX_MOCK_FAIL=1
zp_case "ix times out: nothing" IX_MOCK_SLEEP=3 IX_MOCK_SLEEP_ON=context IX_ISSUE_START_TIMEOUT=1
zp_case "backend down (error record on stdout): nothing" IX_MOCK_CONTEXT_FILE="${FX_IX}/callers_error_backend.json"
zp_case "CLI error record on stdout: nothing" IX_MOCK_CONTEXT_FILE="${FX_IX}/callers_error_cli.json"
_ZP_ERR_TEXT=$(mktemp -p "${TEST_TMPDIR}")
printf 'error code=backend_unreachable message=Ix backend not reachable\n' > "${_ZP_ERR_TEXT}"
zp_case "error line in llm format: nothing" IX_MOCK_CONTEXT_FILE="${_ZP_ERR_TEXT}"

# ix missing: no "ix not found" text by default, from any hook; and never from
# an async hook, even with IX_CLAUDE_HINTS on (Claude Code hands an async hook's
# systemMessage to the model).
zp_no_ix() {
  local _hook="$1" _fx="$2"; shift 2
  local _t; _t=$(mktemp -d -p "${TEST_TMPDIR}")
  _RC=0
  _OUT=$(env TMPDIR="${_t}" IX_HEALTH_CACHE="${_t}/ix-healthy" IX_LEDGER_MODE="off" \
    IX_ERROR_MODE="off" "$@" PATH="${_NO_IX_PATH}" bash "${HOOKS_DIR}/${_hook}" < "${_fx}" 2>/dev/null) || _RC=$?
}
zp_no_ix ix-briefing.sh "${_ZP_START_FIXTURE}"
assert_empty "zero/no ix: ix-briefing.sh prints nothing by default"
zp_no_ix ix-ingest.sh "${FX_IN}/edit_high_risk.json"
assert_empty "zero/no ix: ix-ingest.sh prints nothing by default"
zp_no_ix ix-map.sh "${_ZP_STOP_FIXTURE}"
assert_empty "zero/no ix: ix-map.sh prints nothing by default"
zp_no_ix ix-test-output.sh "${_NH_LONG}"
assert_empty "zero/no ix: ix-test-output.sh prints nothing by default"
zp_no_ix ix-ingest.sh "${FX_IN}/edit_high_risk.json" IX_CLAUDE_HINTS=on
assert_empty "zero/no ix: async ix-ingest.sh prints nothing even with IX_CLAUDE_HINTS=on"
zp_no_ix ix-map.sh "${_ZP_STOP_FIXTURE}" IX_CLAUDE_HINTS=on
assert_empty "zero/no ix: async ix-map.sh prints nothing even with IX_CLAUDE_HINTS=on"
zp_no_ix ix-briefing.sh "${_ZP_START_FIXTURE}" IX_CLAUDE_HINTS=on
if printf '%s' "${_OUT}" | jq -e '.systemMessage' >/dev/null 2>&1; then
  pass "zero/no ix: sync ix-briefing.sh keeps the notice with IX_CLAUDE_HINTS=on"
else
  fail "zero/no ix: sync ix-briefing.sh keeps the notice with IX_CLAUDE_HINTS=on" "got: ${_OUT:0:120}"
fi

# Off means no process: no ix, no jq, no library.
off_case "zero/off: ix-annotate.sh by default" ix-annotate.sh "${_ZP_STOP_FIXTURE}"
off_case "zero/off: ix-annotate.sh with IX_ANNOTATE_MODE=off" ix-annotate.sh "${_ZP_STOP_FIXTURE}" IX_ANNOTATE_MODE=off
off_case "zero/off: ix-briefing.sh with IX_ISSUE_START=off and nothing opted in" ix-briefing.sh "${_ZP_START_FIXTURE}" IX_ISSUE_START=off
off_case "zero/off: ix-dependents.sh by default" ix-dependents.sh "${FX_IN}/edit_high_risk.json"
off_case "zero/off: ix-stop.sh by default" ix-stop.sh "${_ZP_STOP_FIXTURE}"

# Opt-in attribution (IX_ANNOTATE_MODE=brief): only on a prompt that follows a
# turn in which a hook sent [ix] lines (a new ledger record for the session),
# never on a fresh prompt.
_ZP_HOME=$(mktemp -d -p "${TEST_TMPDIR}")
_ZP_ATTR_STATE=$(mktemp -d -p "${TEST_TMPDIR}")
_ZP_ATTR_FIXTURE=$(mktemp -p "${TEST_TMPDIR}" --suffix=.json)
printf '{"session_id":"zp-attr","prompt":"and now?"}' > "${_ZP_ATTR_FIXTURE}"
zp_attr() {
  _RC=0
  _OUT=$(env HOME="${_ZP_HOME}" TMPDIR="${_ZP_ATTR_STATE}" IX_HEALTH_CACHE="${_ZP_ATTR_STATE}/ix-healthy" \
    IX_LEDGER_MODE="on" IX_ERROR_MODE="off" IX_ANNOTATE_MODE="brief" IX_ANNOTATE_CHANNEL="modelSuffix" "$@" PATH="${TESTS_DIR}:${PATH}" \
    bash "${HOOKS_DIR}/ix-briefing.sh" < "${_ZP_ATTR_FIXTURE}" 2>/dev/null) || _RC=$?
  _HOOK_EVENT="UserPromptSubmit"
  check_host_schema "ix-briefing.sh opt-in attribution${*:+ $*}"
}
zp_attr
assert_empty "zero/opt-in attribution: not on a fresh prompt"
mkdir -p "${_ZP_HOME}/.local/share/ix/plugin/ledger"
jq -cn '{ts:"2026-12-05T00:00:00Z", turn_id:"zp-attr", hook_event:"PreToolUse", tool:"Grep", ctx_chars:40}' \
  >> "${_ZP_HOME}/.local/share/ix/plugin/ledger/ledger.jsonl"
zp_attr
assert_additional_context "zero/opt-in attribution: after a turn with [ix] lines" "[ix meta] Attribution:"
zp_attr
assert_empty "zero/opt-in attribution: not again without new [ix] lines"
jq -cn '{ts:"2026-12-05T00:00:01Z", turn_id:"other-session", hook_event:"PreToolUse", tool:"Grep", ctx_chars:40}' \
  >> "${_ZP_HOME}/.local/share/ix/plugin/ledger/ledger.jsonl"
zp_attr
assert_empty "zero/opt-in attribution: another session's [ix] lines don't count"

# Opt-in Pro briefing (IX_CLAUDE_HINTS=on) is the briefing as before.
run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" IX_CLAUDE_HINTS=on IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing.txt"
assert_additional_context "zero/IX_CLAUDE_HINTS=on: Pro session briefing" "[ix] Session briefing:"
for _v in 1 true; do
  run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" IX_CLAUDE_HINTS="${_v}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing.txt"
  assert_additional_context "zero/IX_CLAUDE_HINTS=${_v}: Pro session briefing" "[ix] Session briefing:"
done
for _v in off 0 no; do
  run_hook ix-briefing.sh "${_USER_PROMPT_FIXTURE}" IX_CLAUDE_HINTS="${_v}" IX_MOCK_BRIEFING_FILE="${FX_IX}/briefing.txt"
  assert_empty "zero/IX_CLAUDE_HINTS=${_v}: no briefing"
done

# Static prefix guard runs here too (CI runs it as its own step).
if bash "${TESTS_DIR}/prefix_budget.sh" >/dev/null 2>&1; then
  pass "zero/tests/prefix_budget.sh passes"
else
  fail "zero/tests/prefix_budget.sh passes" "$(bash "${TESTS_DIR}/prefix_budget.sh" 2>&1 | grep FAIL | head -3 | tr '\n' ';')"
fi
_switches_on

# ═════════════════════════════════════════════════════════════════════════════
# hook registry — no dead hooks, no dead switches
#
# Every hooks/*.sh is either registered in hooks/hooks.json, a library the
# hooks source, or a documented command-line helper. Every env default set in
# hooks/lib/index.sh is read by some hook. A script or switch that nothing runs
# still gets shell-checked, documented and kept in sync by hand, and reads as if
# it did something.
# ═════════════════════════════════════════════════════════════════════════════
section "hook registry"

# Sourced by the hooks (ix-errors.sh, ix-lib.sh, ix-ledger.sh) or run by hand
# (ix-report.sh, documented in IX_CLAUDE_PLUGIN_OVERVIEW.md).
# ix-intercept.sh, ix-bash.sh and ix-pre-edit.sh are opt-in: a person registers
# them by hand (README, "Opt-in hooks"), so a default install starts no process
# per Grep, Glob, Bash or Edit call.
_NOT_REGISTERED_OK=" ix-errors.sh ix-lib.sh ix-ledger.sh ix-report.sh ix-intercept.sh ix-bash.sh ix-pre-edit.sh "
_registered=$(jq -r '.hooks[][].hooks[].command' "${HOOKS_DIR}/hooks.json" 2>/dev/null \
  | sed 's|.*/hooks/||' | sort -u)
if [ -z "${_registered}" ]; then
  fail "registry/hooks.json parses" "no commands found in hooks/hooks.json"
else
  pass "registry/hooks.json parses"
fi

_unregistered=""
for _f in "${HOOKS_DIR}"/*.sh; do
  _b=$(basename "${_f}")
  printf '%s\n' "${_registered}" | grep -qxF "${_b}" && continue
  case "${_NOT_REGISTERED_OK}" in *" ${_b} "*) continue ;; esac
  _unregistered="${_unregistered} ${_b}"
done
if [ -n "${_unregistered}" ]; then
  fail "registry/every hook script is registered or a library/helper" "not in hooks.json:${_unregistered}"
else
  pass "registry/every hook script is registered or a library/helper"
fi

_missing=""
while IFS= read -r _b; do
  [ -n "${_b}" ] || continue
  [ -f "${HOOKS_DIR}/${_b}" ] && [ -x "${HOOKS_DIR}/${_b}" ] || _missing="${_missing} ${_b}"
done <<< "${_registered}"
if [ -n "${_missing}" ]; then
  fail "registry/every registered hook exists and is executable" "missing or not executable:${_missing}"
else
  pass "registry/every registered hook exists and is executable"
fi

# A default in lib/index.sh counts as read when a line in another hooks/ file
# that is not a comment names it.
_unread=""
for _v in $(grep -oE '^[A-Z_]+="\$\{[A-Z_]+:-' "${HOOKS_DIR}/lib/index.sh" | cut -d= -f1); do
  grep -rnw "${_v}" "${HOOKS_DIR}" --include='*.sh' --exclude=index.sh \
    | grep -vqE '^[^:]+:[0-9]+:[[:space:]]*#' || _unread="${_unread} ${_v}"
done
if [ -n "${_unread}" ]; then
  fail "registry/every env default in lib/index.sh is read by a hook" "never read:${_unread}"
else
  pass "registry/every env default in lib/index.sh is read by a hook"
fi

# ═════════════════════════════════════════════════════════════════════════════
# Summary
# ═════════════════════════════════════════════════════════════════════════════
printf '\n══════════════════════════════════════════════════════\n'
printf 'Results: %d passed, %d failed\n' "${PASS_COUNT}" "${FAIL_COUNT}"
printf '══════════════════════════════════════════════════════\n'

[ "${FAIL_COUNT}" -eq 0 ]
