#!/usr/bin/env bash
# Copyright 2026 Ix Infrastructure Inc.

# ix-briefing.sh — UserPromptSubmit hook
#
# Fires at the start of each user prompt. By default it says one thing, once:
# on a session's first task-sized prompt, the files Ix trusts as starting points
# for the task -- and nothing when Ix trusts none. Everything else is opt-in,
# because what this hook prints goes into the model's context on every prompt
# and stays there (see "Output contract" in CLAUDE.md):
#   - IX_CLAUDE_HINTS=on (or 1/true): the Ix Pro session briefing, once per
#     10 minutes, when Pro has goals, plans, decisions or bugs on record.
#   - IX_ANNOTATE_MODE=brief (default off): an instruction telling Claude to end
#     its response with a short "Ix" section. Sent only on a prompt that itself
#     carries [ix] lines, or that follows a turn where a hook sent some (the
#     ledger has a new record for this session); never on a plain prompt.
#   - IX_ISSUE_START=off turns the starting points off.
#
# Exit 0 + JSON stdout → hookSpecificOutput.additionalContext, added to the prompt
# Exit 0 + no stdout  → no-op

# One EXIT line with this run's wall time in IX_DEBUG_LOG; nothing when unset.
[ -z "${IX_DEBUG_LOG:-}" ] || source "${BASH_SOURCE[0]%/*}/lib/timing.sh" ix-briefing 2>/dev/null

set -euo pipefail

# Everything off (starting points, hints, attribution): exit before reading
# stdin, jq or the library.
if [ "${IX_ISSUE_START:-on}" = "off" ] && [ "${IX_ANNOTATE_MODE:-off}" = "off" ]; then
  case "${IX_CLAUDE_HINTS:-off}" in on|1|true) ;; *) exit 0 ;; esac
fi

BRIEFING_TTL=600  # 10 minutes
INPUT=$(cat)

# Bail silently if ix is not in PATH
# ── Shared library ────────────────────────────────────────────────────────────
_HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${_HOOK_DIR}/lib/index.sh"

# One budget for every ix call below: start points (IX_ISSUE_START_TIMEOUT, 6s),
# the Pro probe (IX_PRO_PROBE_TIMEOUT, 5s) and the briefing
# (IX_BRIEFING_TIMEOUT, 8s) each keep their own bound, and together end within
# IX_BRIEFING_BUDGET (12s) of the hook starting -- under the 15s hooks.json
# timeout, so the hook still says what it has instead of being killed for it.
ix_budget_start "${IX_BRIEFING_BUDGET:-12}"

# One cache per project root, in the per-user state dir. A single shared
# /tmp/ix-briefing-cache served project A's briefing to a prompt in project B
# for the rest of the TTL.
_briefing_dir=$(ix_payload_project_dir "$INPUT" || true)
_briefing_dir="${_briefing_dir:-$PWD}"
_briefing_root=$(ix_git_root "$_briefing_dir" || printf '%s' "$_briefing_dir")
IX_BRIEFING_CACHE="${IX_STATE_DIR}/briefing-$(hash_string "$_briefing_root")"
_now=$(date +%s)
_channel="${IX_ANNOTATE_CHANNEL:-modelSuffix}"
_mode="${IX_ANNOTATE_MODE:-off}"
_annotation_instruction=""
_hints=0
case "${IX_CLAUDE_HINTS:-off}" in on|1|true) _hints=1 ;; *) ;; esac

if [ "$_mode" != "off" ] && { [ "$_channel" = "modelSuffix" ] || [ "$_channel" = "both" ]; }; then
  # $'...' so each \n is a line break; in plain quotes it reached the model as
  # a backslash and an n (#58).
  _annotation_instruction=$'[ix meta] Attribution: if you received any lines starting with [ix] since the last user message, you must end your response with exactly this final structure and nothing after it:\nIx\n- <short bullet about how ix was used>\n- <optional second short bullet about what ix helped with>\nRules:\n- Use the heading exactly: Ix\n- Use 1 or 2 markdown bullets only\n- Do not write a prose paragraph\n- Do not put anything after the Ix section\n- Each bullet must be short, factual, and derived only from the [ix] lines you actually saw this turn\n- Do not mention search, read, edit, or session context unless it actually happened\n- Do not add an Ix section if you received no [ix] lines this turn\nExample:\nIx\n- surfaced symbol matches before search\n- flagged edit blast radius before modification'
fi

_briefing_fresh=0
if [ -f "$IX_BRIEFING_CACHE" ]; then
  _cached_time=$(head -1 "$IX_BRIEFING_CACHE" 2>/dev/null || echo 0)
  if (( (_now - _cached_time) < BRIEFING_TTL )); then
    _briefing_fresh=1
  fi
fi

# ── Starting points for the task: the session's first prompt ─────────────────
# The session briefing needs Ix Pro and a project with goals, plans or
# decisions on record; on any other project it is empty, and the first prompt
# -- usually the task itself -- got nothing. `ix context --from-issue - --lean`
# (Ix CLI 0.12.0+) reads that prompt as an issue and answers with the files Ix
# trusts as starting points, or with one line saying it trusts none, which is
# not injected. Once per session and project: the mark is claimed before ix
# runs, so a slow or failed run still uses up the one try. The prompt goes to
# ix on stdin and nowhere else. IX_ISSUE_START=off turns it off.
_start_points=""
if [ "${IX_ISSUE_START:-on}" != "off" ]; then
  _session=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
  _prompt=$(echo "$INPUT" | jq -r '.prompt // empty' 2>/dev/null || echo "")
  _start_mark="${IX_STATE_DIR}/start-$(hash_string "${_session}|${_briefing_root}")"
  if [ -n "$_session" ] && [ ! -e "$_start_mark" ] \
      && [ "${#_prompt}" -ge "${IX_ISSUE_START_MIN_CHARS:-40}" ]; then
    : > "$_start_mark"
    ix_health_check
    IX_HOOK_NAME="ix-briefing"
    ix_log_command ix context --from-issue - --lean --format text
    _start_points=$(cd "$_briefing_root" && printf '%s' "$_prompt" \
      | ix_run_bounded "${IX_ISSUE_START_TIMEOUT:-6}" ix context --from-issue - --lean --format text 2>/dev/null) \
      || _start_points=""
    case "$_start_points" in
      # Log Ix's own line, not just the verdict: it says why (nothing in the
      # issue resolved, too many candidates, ...), which is what a debug log
      # is read for. Its first line only, capped at 400 characters.
      "Ix found no confident starting point"*)
        ix_log "SKIP start points (Ix trusts none): $(printf '%s' "$_start_points" | head -1 | tr -d '\r' | cut -c1-400)"
        _start_points="" ;;
      # An error record or anything else that is not Ix's text answer (a CLI
      # that printed its error on stdout): say nothing, never pass it on.
      "{"*|"["*|"error "*|"error:"*|"Error"*)
        ix_log "SKIP start points (not an answer): $(printf '%s' "$_start_points" | head -1 | tr -d '\r' | cut -c1-200)"
        _start_points="" ;;
    esac
    ix_log "START points=${#_start_points} chars"
  fi
fi

# Nothing to say and nothing to fetch: exit before the health check and any
# further ix call. The briefing is fetched only with IX_CLAUDE_HINTS on.
_want_briefing=0
[ "$_hints" -eq 1 ] && [ "$_briefing_fresh" -eq 0 ] && _want_briefing=1
if [ "$_want_briefing" -eq 0 ] && [ -z "$_annotation_instruction" ] && [ -z "$_start_points" ]; then
  exit 0
fi

# ── Health + pro check ────────────────────────────────────────────────────────
ix_health_check
IX_HOOK_NAME="ix-briefing"
_t0=""
ix_log "ENTRY mode=${_mode:-off} channel=${_channel:-?} fresh=${_briefing_fresh} hints=${_hints}"
BRIEFING=""
if [ "$_want_briefing" -eq 1 ] && ix_check_pro; then
  ix_log "RUN ix briefing (stale, Pro available)"
  ix_log_command ix briefing --format text
  _t0=$(ix_now_ms)
  _bfr_err=$(mktemp)
  # text, not json: nothing downstream parses this — it is injected verbatim as
  # additionalContext — and the JSON envelope is pure cost to the model.
  # Measured on this repo's graph: json 4,350 bytes vs text 1,283 (-70%).
  #
  # Not `llm`, despite what it looks like elsewhere: @ix/pro declares only
  # text|json, and asking for a format it does not have never errors, it
  # silently renders text. Verified byte-identical output for both.
  _fetched_ok=1
  BRIEFING=$(ix_run_bounded "${IX_BRIEFING_TIMEOUT:-8}" ix briefing --format text 2>"$_bfr_err") || {
    _exit=$?
    ix_capture_async "ix" "ix-briefing" "ix briefing failed" "$_exit" \
      "ix briefing" "$(head -3 "$_bfr_err")"
    rm -f "$_bfr_err"
    BRIEFING=""
    _fetched_ok=0
  }
  rm -f "$_bfr_err"

  # Say nothing rather than say nothing at length. A briefing with no goals,
  # plans, decisions or bugs is a header, often a "Graph is stale" line, and at
  # most a Recent Changes list -- usually `rev N Parsed <file>` rows. That names
  # no command, gives no guidance and tells the model not to trust the graph,
  # so Recent Changes alone does not count as something to say.
  if [ -n "$BRIEFING" ] && ! printf '%s' "$BRIEFING" \
      | grep -qE '^(Goals|Plans|Recent Decisions|Open Bugs) \([1-9]'; then
    ix_log "SKIP briefing (no goals, plans, decisions or bugs)"
    BRIEFING=""
  fi

  # In a briefing that is kept, a Recent Changes section made only of parse
  # events (`rev N Parsed <file>`) goes too; one row that is anything else is a
  # real change, and the section stays verbatim. A section runs from its
  # heading to the next blank line or unindented line; the blank line ending
  # it goes with it. Before the cap, so the cap measures what is sent. POSIX
  # awk classes only: the hooks run on macOS with BSD awk.
  if [ -n "$BRIEFING" ] && _filtered=$(printf '%s\n' "$BRIEFING" | awk '
      function flush() {
        kept = (other || rows == 0)
        if (kept) printf "%s", buf
        in_rc = 0; rows = 0; other = 0; buf = ""
      }
      in_rc && /^[[:space:]]*$/ { flush(); if (kept) print; next }
      in_rc && /^[^[:space:]]/  { flush() }
      in_rc {
        buf = buf $0 "\n"; rows++
        if ($0 !~ /^[[:space:]]*rev [^[:space:]]+ Parsed /) other = 1
        next
      }
      /^Recent Changes \([0-9]/ { in_rc = 1; buf = $0 "\n"; rows = 0; other = 0; next }
      { print }
      END { if (in_rc) flush() }
    '); then
    if [ "${#_filtered}" -ne "${#BRIEFING}" ]; then
      ix_log "DROP briefing Recent Changes (parse events only)"
    fi
    BRIEFING="$_filtered"
  fi

  # A project with a long plan list can run away with the prompt. 2 KB, not the
  # 1 KB first proposed: a normal text briefing measures ~1.3 KB here, so a 1 KB
  # cap would truncate the ordinary case rather than the runaway one.
  _cap="${IX_BRIEFING_MAX_CHARS:-2048}"
  if [ -n "$BRIEFING" ] && [ "${#BRIEFING}" -gt "$_cap" ]; then
    ix_log "TRUNCATE briefing ${#BRIEFING} -> ${_cap} chars"
    BRIEFING="${BRIEFING:0:$_cap}
… briefing truncated at ${_cap} characters"
  fi

  # Hold the TTL on any successful fetch, including one deliberately suppressed
  # above. Caching only non-empty content means a project with nothing to report
  # re-runs `ix briefing` on every single prompt — the shape of bug P-3 fixed in
  # the Pro probe, in a second place.
  #
  # Spelled out rather than `[ -n "$BRIEFING" ] && echo ...` inside the group:
  # a trailing test that fails is the group's exit status, and under `set -e`
  # that ends the hook.
  if [ "$_fetched_ok" -eq 1 ]; then
    if [ -n "$BRIEFING" ]; then
      { echo "$_now"; echo "$BRIEFING"; } > "$IX_BRIEFING_CACHE"
    else
      echo "$_now" > "$IX_BRIEFING_CACHE"
    fi
  fi
  # Pro answered but had nothing worth saying (every group empty, or only parse
  # events): inject nothing. A fixed "Pro is available, nothing on record" line
  # on every briefing tells the model nothing it can act on, and a line that
  # never changes is one the model learns to ignore. Skills read a missing
  # briefing as "no Pro, or nothing on record" (skills/shared.md).
  ix_log "BRIEFING result=${#BRIEFING} chars"
elif [ "$_hints" -eq 0 ]; then
  ix_log "SKIP briefing (IX_CLAUDE_HINTS off)"
elif [ "$_briefing_fresh" -eq 1 ]; then
  ix_log "SKIP briefing TTL fresh"
else
  ix_log "SKIP briefing (no Pro or failed)"
fi

_elapsed_ms=0
[ -n "$_t0" ] && _elapsed_ms=$(( $(ix_now_ms) - _t0 ))

_context=""
if [ -n "$_start_points" ]; then
  _context="[ix] Starting points for this task, from Ix's graph (a starting point, not a restriction; verify anything you rely on):"$'\n'"${_start_points}"
  # Optional: one line saying `ix` is a command in the model's shell. Off by
  # default: in agent runs on real tasks the model never ran an `ix` command
  # after reading it, so the line only added prompt text. The start points
  # above are what changed where it looked first. IX_BRIEFING_TOOL_HINT=on
  # (or 1/true) adds it back, beside start points only.
  case "${IX_BRIEFING_TOOL_HINT:-off}" in
    on|1|true) _context="${_context}"$'\n'"Ix also answers in this shell: ix callers <symbol> / ix impact <symbol> (who uses it, what breaks if it changes), ix locate <name> (where it is defined). Read-only; cheaper than repeated grep for common names." ;;
    *) ;;
  esac
  ix_ledger_append "UserPromptSubmit" "StartPoints" "${#_context}" "context" "1" "" "0" \
    "pointed at the files Ix trusts as starting points for the task."
fi
if [ -n "$BRIEFING" ]; then
  _briefing_block="[ix] Session briefing:"$'\n'"${BRIEFING}"
  if [ -n "$_context" ]; then
    _context="${_context}"$'\n'"${_briefing_block}"
  else
    _context="${_briefing_block}"
  fi
  ix_ledger_append "UserPromptSubmit" "Briefing" "${#_context}" "briefing" "1" "" "$_elapsed_ms" \
    "loaded project context up front from goals, plans, and recent decisions."
fi
# The attribution instruction (opt-in) goes only where it can apply: with [ix]
# lines in this prompt's own context, or after a turn in which a hook sent some
# (the session's last ledger record differs from the one seen at the previous
# prompt). The mark is updated on every prompt, after this hook's own ledger
# records, so they don't count for the next one.
if [ -n "$_annotation_instruction" ]; then
  _a_session=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
  _a_last=""
  if [ -n "$_a_session" ] && [ -f "$IX_LEDGER_FILE" ]; then
    _a_last=$(tail -200 "$IX_LEDGER_FILE" 2>/dev/null \
      | grep -F "\"turn_id\":\"${_a_session}\"" | tail -1 || true)
  fi
  _a_mark="${IX_STATE_DIR}/annotate-$(hash_string "${_a_session:-none}")"
  _a_prev=$(cat "$_a_mark" 2>/dev/null || true)
  if [ -n "$_context" ] || { [ -n "$_a_last" ] && [ "$_a_last" != "$_a_prev" ]; }; then
    if [ -n "$_context" ]; then
      _context="${_context}"$'\n'"${_annotation_instruction}"
    else
      _context="${_annotation_instruction}"
    fi
    # Re-read: this hook may just have added its own records.
    if [ -n "$_a_session" ] && [ -f "$IX_LEDGER_FILE" ]; then
      _a_last=$(tail -200 "$IX_LEDGER_FILE" 2>/dev/null \
        | grep -F "\"turn_id\":\"${_a_session}\"" | tail -1 || true)
    fi
  else
    ix_log "SKIP attribution instruction (no [ix] lines this prompt or last turn)"
  fi
  printf '%s\n' "$_a_last" > "$_a_mark" 2>/dev/null || true
fi

[ -n "$_context" ] || { ix_log "DECISION silent (no content to inject)"; exit 0; }
ix_log "DECISION injecting ${#_context} chars additionalContext"
ix_log_injection "additionalContext" "$_context"

ix_emit_context "UserPromptSubmit" "$_context"
exit 0
