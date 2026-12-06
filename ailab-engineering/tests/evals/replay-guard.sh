#!/usr/bin/env bash
# Replay recorded tool calls through a build's PreToolUse guards (0.2.4).
# Deterministic and non-interactive: every call is sent to guard-bash.sh or
# guard-paths.sh as a JSON payload on stdin and is NEVER executed.
#
#   bash tests/evals/replay-guard.sh <corpus.jsonl> <plugin-dir> <out.tsv> [jobs]
#
# corpus.jsonl: one object per line with sid, cwd and either command (Bash) or
# tool + file_path (Write/Edit/MultiEdit/NotebookEdit); tests/evals/extract-tool-calls.py
# builds it from Claude Code transcripts. Replays read the real filesystem and the
# owner's protected-paths config but use a private plugin data directory (no owner
# grants, nothing written to the live guard.log). The payload carries the session's
# Claude Code scratchpad_dir as Claude Code >= 2.1.337 sends it.
# REPLAY_PLUGIN_ROOT=<dir> runs <plugin-dir>'s scripts as if installed at <dir> (the hook's
# CLAUDE_PLUGIN_ROOT), so assignments of the installed path replay as they ran; <dir> must hold
# the same config/ as <plugin-dir>.
# out.tsv: <line> TAB <decision allow|ask|deny|redirect> TAB <tool> TAB <reason>
set -u
[[ $# -ge 3 ]] || { sed -n '2,19p' "$0"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "replay needs jq" >&2; exit 1; }
CORPUS="$1"; PLUGIN="$(cd "$2" && pwd)"; OUT="$3"; JOBS="${4:-8}"
if [[ -n "${REPLAY_PLUGIN_ROOT:-}" ]]; then
  diff -rq "$REPLAY_PLUGIN_ROOT/config" "$PLUGIN/config" >/dev/null || { echo "REPLAY_PLUGIN_ROOT: config/ differs from $PLUGIN" >&2; exit 2; }
fi
DATA="$(mktemp -d /tmp/ailab-replay.XXXXXX)"
trap 'rm -rf -- "$DATA"' EXIT
export CLAUDE_PLUGIN_ROOT="${REPLAY_PLUGIN_ROOT:-$PLUGIN}" CLAUDE_PLUGIN_DATA="$DATA" PLUGIN DATA
unset AILAB_PLUGIN_ROOT AILAB_DATA_DIR AILAB_SESSION_ID CLAUDE_CODE_SESSION_ID

one() { # <record file DATA/rec/<line number>>
  local n="${1##*/}" rec payload tool script out rc err
  rec="$(cat -- "$1")"; n=$((10#$n + 1))
  tool="$(jq -r '.tool // "Bash"' <<<"$rec")"
  payload="$(jq -c --arg uid "$(id -u)" '
    {session_id: .sid, cwd: .cwd, hook_event_name: "PreToolUse", tool_name: (.tool // "Bash"),
     tool_input: (if (.tool // "Bash") == "Bash" then {command: .command} else {file_path: .file_path} end)}' <<<"$rec")"
  if [[ "$tool" == Bash ]]; then script="$PLUGIN/scripts/guard-bash.sh"; else script="$PLUGIN/scripts/guard-paths.sh"; fi
  # Claude Code 2.1.337: scratchpad_dir = <tmp>/claude-<uid>/s/<sha256(lower(session id)) as BE uint64 mod 1e12>/scratchpad
  local sid h v M=1000000000000
  sid="$(jq -r '.sid // ""' <<<"$rec")"
  if [[ "$sid" =~ ^[A-Za-z0-9_-]+$ ]]; then
    h="$(printf '%s' "${sid,,}" | sha256sum | cut -c1-16)"; v=$((16#$h))
    if (( v < 0 )); then v=$(( (v % M + M + 73709551616) % M )); else v=$(( v % M )); fi
    payload="$(jq -c --arg d "/tmp/claude-$(id -u)/s/$(printf '%012d' "$v")/scratchpad" '. + {scratchpad_dir: $d}' <<<"$payload")"
  fi
  err="$(mktemp "$DATA/err.XXXXXX")"
  out="$(printf '%s' "$payload" | (cd /tmp && timeout 30 "$script") 2>"$err")"; rc=$?
  local dec reason=""
  if (( rc == 2 )) && grep -qE "(SCRATCH_CLEANUP|UNRESOLVED_DELETE|GIT_STAGE)_REDIRECT" "$err"; then dec=redirect; reason="$(head -c 300 "$err")"
  elif (( rc == 2 )); then dec=deny; reason="$(head -1 "$err" | head -c 300)"
  elif [[ "$out" == *'"permissionDecision":"ask"'* ]]; then dec=ask; reason="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | head -c 300)"
  elif (( rc == 0 )); then dec=allow
  else dec="error($rc)"; reason="$(head -1 "$err" | head -c 300)"; fi
  rm -f -- "$err"
  printf '%s\t%s\t%s\t%s\n' "$n" "$dec" "$tool" "${reason//$'\t'/ }"
}
export -f one

mkdir "$DATA/rec" && split -l 1 -a 6 -d -- "$CORPUS" "$DATA/rec/"
find "$DATA/rec" -type f -print0 | xargs -0 -n 1 -P "$JOBS" bash -c 'one "$1"' _ | sort -n >"$OUT"
awk -F'\t' '{ c[$2]++ } END { for (k in c) printf "%s %d\n", k, c[k] }' "$OUT" | sort
