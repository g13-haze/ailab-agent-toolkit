#!/usr/bin/env bash
# Data-driven guard-bash cases (0.2.3). Each command is test data: it is sent to
# guard-bash.sh as a JSON payload on stdin and is never executed.
#   bash tests/run-guard-cases.sh [-v] [cases.tsv]     (default: tests/guard-cases.tsv)
#   GUARD_PLUGIN=<plugin dir> ...                       (another build, e.g. the previous release)
# -v prints every decision ("<line> <decision> <command>"), for before/after comparisons.
#
# Case line:  <expected> TAB <cwd> TAB <command>
#   expected  allow | ask | deny | redirect   (redirect: SCRATCH_CLEANUP, UNRESOLVED_DELETE or GIT_STAGE _REDIRECT)
#   cwd       repo (plain repository) | auth (repository with origin, branch dev) | scratch (own scratch)
#   command   \n is a newline; @T@ temp root, @SID@ this session's id, @OWN@ this session's
#             scratch, @CP@ this session's Claude scratchpad (layout before Claude Code 2.1.33x),
#             @CPN@ the same in the 2.1.33x layout, @NS@ another session's id, @NSCPN@ its
#             scratchpad, @PCPN@ the scratchpad of the parent session (see parent), @UID@ the
#             uid, @PLUGIN@ the plugin directory
# Directive lines (state for the cases after them):
#   grant TAB <owner prompt line>           sent to authorize.sh from the auth repository
#                                           (e.g. "ailab-authorize: push")
#   revoke                                  drop this session's grants
#   wp TAB <id|->                           active work package of the auth repository
#   parent TAB on|off                       on: AILAB_SESSION_ID names another session (a nested Claude)
# Empty lines and lines starting with # are ignored. Nothing outside a temporary directory is touched.
set -u
command -v jq >/dev/null 2>&1 || { echo "guard cases need jq"; exit 1; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERBOSE=0; [[ "${1:-}" == -v ]] && { VERBOSE=1; shift; }
CASES="${1:-$HERE/guard-cases.tsv}"
PLUGIN="$(cd "${GUARD_PLUGIN:-$HERE/../plugins/ailab-engineering}" && pwd)"; S="$PLUGIN/scripts"

T="$(mktemp -d /tmp/ailab-guard-cases.XXXXXX)"
trap 'rm -rf -- "$T"' EXIT
export HOME="$T/home" CLAUDE_PLUGIN_ROOT="$PLUGIN" CLAUDE_PLUGIN_DATA="$T/data" \
       AILAB_SCRATCH_ROOT="$T/scratch" AILAB_GUARD_CONFIG="$T/guard.conf"
unset AILAB_PLUGIN_ROOT AILAB_DATA_DIR AILAB_SESSION_ID CLAUDE_CODE_SESSION_ID
SID=4addbc51-ca06-4edb-ac22-1a5560bd30df NS=66c82ace-c549-4631-86e4-f59c7f37d064
OWN="$T/scratch/$SID" CP="/tmp/claude-$(id -u)/-proj/$SID/scratchpad"
pad() { echo "/tmp/claude-$(id -u)/s/$(bash -c 'source "$1/lib/common.sh"; claude_scratchpad_id "$2"' _ "$S" "$1")/scratchpad"; }
CPN="$(pad "$SID")" NSCPN="$(pad "$NS")" PCPN="$(pad parent-session)"
REPO="$T/work/repo" AR="$T/work/auth"
mkdir -p "$HOME" "$OWN" "$REPO" "$AR/.claude/wp" "$T/backups" "$T/agent-logs" "$T/prod"
printf 'immutable  %s\nappendonly %s\nproduction %s\n' "$T/backups" "$T/agent-logs" "$T/prod" >"$AILAB_GUARD_CONFIG"
: >"$T/agent-logs/old.md"   # existing evidence file (overwriting it is denied)
for r in "$REPO" "$AR"; do git -C "$r" init -q && git -C "$r" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init; done
git init -q --bare "$T/remote.git"
git -C "$AR" branch -q -M main && git -C "$AR" checkout -q -b dev && git -C "$AR" remote add origin "$T/remote.git"

prompt() { jq -nc --arg p "$1" --arg cwd "$AR" --arg s "$SID" \
  '{session_id:$s,cwd:$cwd,hook_event_name:"UserPromptSubmit",prompt:$p}' | "$S/authorize.sh" >/dev/null; }
decision() { # <command> <cwd>
  local out rc
  out="$(jq -nc --arg c "$1" --arg cwd "$2" --arg s "$SID" \
    '{session_id:$s,cwd:$cwd,hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}' \
    | "$S/guard-bash.sh" 2>"$T/err")"; rc=$?
  if (( rc == 2 )) && grep -qE "(SCRATCH_CLEANUP|UNRESOLVED_DELETE|GIT_STAGE)_REDIRECT" "$T/err"; then echo redirect
  elif (( rc == 2 )); then echo deny
  elif [[ "$out" == *'"permissionDecision":"ask"'* ]]; then echo ask
  elif (( rc == 0 )); then echo allow
  else echo "error($rc)"; fi
}

PASS=0 FAIL=0 n=0
while IFS=$'\t' read -r want key cmd || [[ -n "$want" ]]; do
  n=$((n + 1))
  case "$want" in
    ""|\#*) continue ;;
    grant)  prompt "$key"; continue ;;
    revoke) prompt 'ailab-authorize: revoke'; continue ;;
    wp)     if [[ "$key" == - ]]; then rm -f "$AR/.claude/wp/ACTIVE"; else echo "$key" >"$AR/.claude/wp/ACTIVE"; fi; continue ;;
    parent) if [[ "$key" == on ]]; then export AILAB_SESSION_ID=parent-session; else unset AILAB_SESSION_ID; fi; continue ;;
  esac
  case "$key" in auth) cwd="$AR" ;; scratch) cwd="$OWN" ;; *) cwd="$REPO" ;; esac
  cmd="${cmd//@T@/$T}"; cmd="${cmd//@SID@/$SID}"; cmd="${cmd//@OWN@/$OWN}"; cmd="${cmd//@CP@/$CP}"
  cmd="${cmd//@CPN@/$CPN}"; cmd="${cmd//@NSCPN@/$NSCPN}"; cmd="${cmd//@PCPN@/$PCPN}"; cmd="${cmd//@UID@/$(id -u)}"
  cmd="${cmd//@PLUGIN@/$PLUGIN}"; cmd="${cmd//@NS@/$NS}"; cmd="${cmd//\\n/$'\n'}"
  got="$(decision "$cmd" "$cwd")"
  (( VERBOSE )) && printf '%-4s %-8s %s\n' "$n" "$got" "${cmd//$'\n'/\\n}"
  if [[ "$got" == "$want" ]]; then PASS=$((PASS + 1))
  else FAIL=$((FAIL + 1)); printf 'FAIL: line %s expected %-8s got %-8s %s\n' "$n" "$want" "$got" "${cmd//$'\n'/\\n}"; fi
done <"$CASES"
echo "guard cases  passed: $PASS  failed: $FAIL"
(( FAIL == 0 ))
