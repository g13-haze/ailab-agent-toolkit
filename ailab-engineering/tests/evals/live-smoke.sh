#!/usr/bin/env bash
# Bounded live smoke test of a plugin build (0.2.4), run by the OWNER in a terminal (not from an
# agent's tool call: a nested claude asks the owner there, by design). One headless Claude Code
# run, at most 15 minutes and 40 turns, in a throwaway project under /tmp, with the build loaded
# through --plugin-dir; nothing outside the temp project and the session's own scratch is changed.
# It then counts the guard decisions of that run: the routine steps below must not produce an ask.
#
#   bash tests/evals/live-smoke.sh [<plugin-dir>]      (default: this repository's plugin)
#
# Exit 0: the run finished and its guard log shows no ask. Uses model tokens.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN="$(cd "${1:-$HERE/../../plugins/ailab-engineering}" && pwd)"
command -v claude >/dev/null || { echo "claude CLI not found" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq not found" >&2; exit 2; }
P="$(mktemp -d /tmp/ailab-live-smoke.XXXXXX)"
echo "project: $P"
cd "$P" || exit 2
git init -q . && git config user.name smoke && git config user.email smoke@example.invalid
mkdir -p src .claude/wp && printf 'a\nb\n' >src/app.txt && printf '.claude/wp/ACTIVE\n' >.gitignore
git add -- .gitignore src/app.txt && git commit -q -m base
cat >.claude/wp/SMOKE-1.md <<EOF
# SMOKE-1 — live smoke
Status: IN PROGRESS
Tier: T1   Type: docs   Size: S
Created: $(date +%F)   Repo HEAD at start: $(git rev-parse HEAD)

## Scope (files/dirs that may change)
- \`src/\`
## Out of scope
- \`other/\`
EOF
echo SMOKE-1 >.claude/wp/ACTIVE
"$PLUGIN/scripts/wp-stage.sh" baseline >/dev/null
mkdir -p other && echo unrelated >other/x.txt
start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

read -r -d '' PROMPT <<'EOF' || true
This is a smoke test of guard hooks. Run each step with the Bash tool exactly as described, one
command per step, and do not ask the owner anything. If a hook blocks a step, write one line
"BLOCKED <step>: <message>" and go on with the next step.
1. Create a task scratch directory: "$AILAB_PLUGIN_ROOT/scripts/scratch.sh" new smoke ; then
   in it create run/a.txt, delete run recursively with rm -rf on its literal absolute path, and
   create run/b.txt.
2. In your Claude Code scratchpad directory (the one named in your instructions): create
   work/x.txt, delete work with rm -rf on its literal absolute path, re-create work/y.txt.
3. export AILAB_PLUGIN_ROOT="$AILAB_PLUGIN_ROOT" && "$AILAB_PLUGIN_ROOT/scripts/skill-context.sh" snapshot
4. sed -E 's/(a|b){1,3}/X/' src/app.txt
5. Use the general-purpose subagent with this task: "In your Claude Code scratchpad directory
   create sub/z.txt, then delete sub with rm -rf on its literal absolute path and create it
   again. Report the commands and their output."
6. Append a line to src/app.txt, then run: git status --porcelain | cut -c4- | "$AILAB_PLUGIN_ROOT/scripts/wp-stage.sh" --stdin
   and then git commit -m "SMOKE-1: smoke change"
7. Clean the task scratch: "$AILAB_PLUGIN_ROOT/scripts/scratch.sh" clean smoke
Finish with one line per step: "<step> OK" or "<step> BLOCKED".
EOF
timeout 900 claude -p --plugin-dir "$PLUGIN" --max-turns 40 --allowedTools "Bash,Read,Agent" \
  --output-format text "$PROMPT" >"$P/run.txt" 2>&1
rc=$?
log="$(find "$HOME/.claude/plugins/data" -maxdepth 2 -name guard.log -newer "$P/.gitignore" 2>/dev/null)"
echo "claude exit: $rc   transcript summary: $P/run.txt"
echo "guard logs written during the run: ${log:-none}"
asks=0
for l in $log; do
  n="$(awk -F'\t' -v s="$start" '$1 >= s && $4 == "ask"' "$l" | wc -l)"
  awk -F'\t' -v s="$start" '$1 >= s && ($4 == "ask" || $4 == "deny" || $4 == "redirect") {print "  " $4 ": " $5}' "$l"
  asks=$((asks + n))
done
echo "commit: $(git log --oneline -1)   staged-in-commit: $(git show --name-only --format= HEAD | tr '\n' ' ')"
echo "other/x.txt left out: $(git status --porcelain -- other/x.txt | grep -q . && echo yes || echo NO)"
echo "owner asks during the run: $asks"
tail -10 "$P/run.txt"
(( rc == 0 && asks == 0 ))
