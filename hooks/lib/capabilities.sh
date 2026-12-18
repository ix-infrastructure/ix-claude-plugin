#!/usr/bin/env bash
# Copyright 2026 Ix Infrastructure Inc.

# hooks/lib/capabilities.sh — does the ix on PATH have a given `ix hook`?
#
# A hook that wraps an `ix hook <name>` subcommand newer than the released CLIs
# asks `ix capabilities --format json` once per session and keeps the answer,
# so a CLI without it (every CLI before `ix capabilities` existed answers
# "unknown command" and exits 1) costs one probe per session and then nothing:
# no ix, no jq, no output, on every later call.
#
# Two steps, so the warm path needs neither the library nor a process:
#   ix_caps_cached NAME INPUT  — before the library. Returns 0 when this
#       session's cached answer lists NAME, 1 when it does not or ix is not on
#       PATH, 2 when there is no answer yet. Bash builtins only (`command -v`,
#       a regex on INPUT for session_id, `read` from the cache file).
#   ix_caps_probe NAME         — after sourcing lib/index.sh, on return 2:
#       runs the probe, bounded by IX_CAPABILITIES_TIMEOUT (3s), caches the
#       hook list (empty on any failure, non-JSON or an unknown schema) and
#       returns 0 when it lists NAME.
#
# The cache lives in the plugin's per-user state dir (IX_STATE_DIR in
# ix-lib.sh), one file per session: `capabilities-<session_id>`. Ix asks for
# once per session, not across sessions: installing or upgrading ix changes the
# answer without anything here noticing. Files a day old are dropped on the
# next probe.

_IX_CAPS_SCHEMA="ix-capabilities/1"
_IX_CAPS_SID=""

# ix_caps_cached NAME INPUT
ix_caps_cached() {
  local _name="$1" _in="${2:-}" _d _f="" _line=""
  local _re='"session_id"[[:space:]]*:[[:space:]]*"([^"\\]*)"'
  command -v ix >/dev/null 2>&1 || return 1
  _IX_CAPS_SID="none"
  if [[ "${_in}" =~ ${_re} ]] && [ -n "${BASH_REMATCH[1]}" ]; then
    _IX_CAPS_SID="${BASH_REMATCH[1]//[^A-Za-z0-9_.-]/_}"
  fi
  # The state dir ix-lib.sh would pick, if it exists yet (same order and
  # ownership checks); no mkdir here.
  for _d in "${TMPDIR:-/tmp}/ix-plugin-cache-${UID:-0}" \
            "${XDG_STATE_HOME:-${HOME:-/nonexistent}/.local/state}/ix-claude-plugin"; do
    if [ -d "${_d}" ] && [ -O "${_d}" ] && [ ! -L "${_d}" ]; then
      _f="${_d}/capabilities-${_IX_CAPS_SID}"
      break
    fi
  done
  { [ -n "${_f}" ] && [ -f "${_f}" ] && [ ! -L "${_f}" ]; } || return 2
  IFS= read -r _line < "${_f}" 2>/dev/null || true
  [[ " ${_line} " == *" ${_name} "* ]]
}

# ix_caps_probe NAME — needs lib/index.sh (ix_run_bounded, ix_log, IX_STATE_DIR).
ix_caps_probe() {
  local _name="$1" _out="" _hooks="" _f
  _f="${IX_STATE_DIR}/capabilities-${_IX_CAPS_SID:-none}"
  _out=$(ix_run_bounded "${IX_CAPABILITIES_TIMEOUT:-3}" ix capabilities --format json 2>/dev/null) || _out=""
  _hooks=$(printf '%s' "${_out}" | jq -r --arg s "${_IX_CAPS_SCHEMA}" '
      select(type == "object" and .schema == $s)
      | [(.hooks // [])[] | select(type == "string" and test("^[a-z0-9-]+$"))]
      | join(" ")' 2>/dev/null | head -n 1) || _hooks=""
  ix_log "CAPS ix capabilities: hooks=[${_hooks}]"
  find "${IX_STATE_DIR}" -maxdepth 1 -type f -name 'capabilities-*' -mmin +1440 -delete 2>/dev/null || true
  { [ ! -L "${_f}" ] && printf '%s\n' "${_hooks}" > "${_f}"; } 2>/dev/null || true
  [[ " ${_hooks} " == *" ${_name} "* ]]
}
