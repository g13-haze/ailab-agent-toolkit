#!/usr/bin/env bash
# PreToolUse guard for the Bash tool.
#
# Decisions:
#   deny (exit 2)  - irreversible or explicitly forbidden by A.I. Lab rules
#   ask  (JSON)    - legitimate but needs the owner's eyes (push, restarts, migrations ...)
#   allow (exit 0) - everything else; the normal permission flow still applies
#
# This is a guardrail, not a sandbox: a deliberately obfuscated command can get
# past it. It exists to stop the common, accidental, expensive mistakes, while
# staying quiet on normal development commands (false positives teach agents to
# work around hooks).

set -u
umask 077
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

read_hook_input
if [[ "$(json_parser)" == "none" ]]; then
  printf '%s\n' "[ailab-engineering] BLOCKED: no JSON parser available (jq, node, python3). Fail-closed." >&2
  exit 2
fi

CMD="$(json_get .tool_input.command)"
[[ -z "$CMD" ]] && exit 0
SID="$(json_get .session_id)"
CWD="$(json_get .cwd)"
CWD="${CWD:-$PWD}"
[[ -d "$CWD" ]] && CWD="$(cd "$CWD" 2>/dev/null && pwd -P || printf '%s' "$CWD")"
load_protected_paths
# 0.2.4: this session's temporary workspaces (lib/common.sh); a Claude session started
# from another session's tool call inherits that session's AILAB_SESSION_ID and also owns
# its parent's.
own_temp_hook "$SID"

ASKS=() REDIRECTS=() UNRESOLVED=()
ask_later() { ASKS+=("$1"); }
deny()      { emit_deny guard-bash "$1" "$CMD"; }

# ---------------------------------------------------------------------------
# 0. Normalize
#    - drop heredoc bodies (file contents and commit messages are data, not commands)
#    - blank quoted commit messages and echo/printf strings
#    - flatten to one line for the regex rules
# ---------------------------------------------------------------------------
strip_heredocs() {
  local line delim="" tabs=0 out="" cmp
  local re='(^|[^<])<<(-?)[[:space:]]*["'"'"']?([A-Za-z_][A-Za-z0-9_]*)["'"'"']?'
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ -n "$delim" ]]; then
      cmp="$line"
      (( tabs )) && cmp="${cmp#"${cmp%%[!$'\t']*}"}"
      [[ "$cmp" == "$delim" ]] && delim=""
      continue
    fi
    if [[ "$line" =~ $re ]]; then
      delim="${BASH_REMATCH[3]}"
      [[ -n "${BASH_REMATCH[2]}" ]] && tabs=1 || tabs=0
    fi
    out+="$line"$'\n'
  done <<<"$1"
  printf '%s' "$out"
}

# join_continuations : a line ending in an odd number of backslashes continues on
# the next line (an even number is a literal backslash and ends the line).
join_continuations() {
  local line out="" pend="" bs
  while IFS= read -r line || [[ -n "$line" ]]; do
    bs="${line##*[!\\]}"; [[ "$line" =~ ^\\+$ ]] && bs="$line"
    if (( ${#bs} % 2 == 1 )); then pend+="${line%\\} "; continue; fi
    out+="$pend$line"$'\n'; pend=""
  done <<<"$1"
  [[ -n "$pend" ]] && out+="$pend"$'\n'
  printf '%s' "$out"
}

# strip_comments (0.2.2) : drop shell comments ("ls  # then git push") so a
# command named in a comment is not a command. Quote state is tracked across
# lines; a comment ends at the newline even after a backslash, so this runs
# before join_continuations. Whenever the quoting cannot be followed reliably
# (command substitution, ${...}, backticks, $'...', unbalanced quotes, more than 4,000 characters)
# the text is returned unchanged and the strict view applies as before.
strip_comments() {
  local s="$1" out="" c q="" prev=$'\n' i n LC_ALL=C
  n=${#s}
  if [[ "$s" != *'#'* || "$s" == *'`'* || "$s" == *'$('* || "$s" == *'${'* || "$s" == *"\$'"* ]] || (( n > 4000 )); then
    printf '%s' "$s"; return
  fi
  for (( i = 0; i < n; i++ )); do
    c="${s:i:1}"
    if [[ -n "$q" ]]; then
      if [[ "$c" == "$q" ]]; then q=""
      elif [[ "$q" == '"' && "$c" == '\' ]]; then out+="$c"; i=$((i + 1)); c="${s:i:1}"
      fi
    else
      case "$c" in
        '\') out+="$c"; i=$((i + 1)); out+="${s:i:1}"; prev=x; continue ;;
        "'"|'"') q="$c" ;;
        '#')
          if [[ "$prev" == [[:space:]\;\&\|\(\)] ]]; then
            while (( i + 1 < n )) && [[ "${s:i+1:1}" != $'\n' ]]; do i=$((i + 1)); done
            continue
          fi ;;
      esac
    fi
    out+="$c"; prev="$c"
  done
  [[ -z "$q" ]] || { printf '%s' "$s"; return; }
  printf '%s' "$out"
}

SAN="$(join_continuations "$(strip_comments "$(strip_heredocs "$CMD")")")"
# FLAT: the command on one line. 0.2.3: the quoted value of -m/--message/-F/--file (MSG)
# and the first quoted argument of echo/printf (STR) are blanked further down by
# quoted_view. The 0.2.0 seds matched them from inside other strings too, which hid what
# followed: `grep -n 'commit -m "' f; rm -rf x; echo "done"`.
FLAT="$(printf '%s' "$SAN" | tr '\n' ';' | tr -s ' \t' '  ')"

B='(^|[[:space:];&|(`!{"'"'"'])'          # start-of-command boundary (also inside bash -c "...")
E='([[:space:];&|)`"'"'"']|$)'            # end-of-token boundary
E_BARE='[[:space:]]*([;&|)`"'"'"']|$)'    # nothing follows
GIT="${B}([^[:space:];&|]*/)?git([[:space:]]+(-C|-c|--git-dir|--work-tree)([[:space:]]+|=)[^[:space:];&|]+|[[:space:]]+--no-pager)*[[:space:]]+"
DOCKER="${B}(sudo[[:space:]]+)?([^[:space:];&|]*/)?docker"
Q='["'"'"']?'                             # optional quote around a pathspec

has()  { printf '%s' "$FLAT" | grep -Eq -- "$1"; }
hasi() { printf '%s' "$FLAT" | grep -Eiq -- "$1"; }

# PUB (0.2.0): a view of the command in which quoted multi-word strings are data
# (grep patterns, PR titles and bodies, commit messages) and are blanked, unless
# they are the script of `sh -c` / `eval` or contain a command substitution,
# which executes. Single quoted words are unquoted, so `"gh" pr merge` is still seen.
# 0.2.3: names that are only looked up or listed (command -v gh, which gh,
# type gh, ls ~/.local/bin/gh, find -name gh) are data too, up to a $(, ` or (.
# 0.2.4: so are the words of a for/select list (for c in ssh gh git; do command -v "$c"; done).
# 0.2.3: the quoted strings are found by quoted_view, which follows quotes as bash reads
# them. The 0.2.0 seds paired quote characters, so an escaped quote or a quote inside
# the other kind of string hid what followed: `echo "a\"b"; gh pr merge 1; echo "c\"d"`.
# quoted_view <text> [msg]
#   msg (FLAT): the quoted value of -m/--message/-F/--file becomes MSG and the first
#     quoted argument of echo/printf becomes STR (not when PIPE_RUN); the rest is copied,
#     also a string that holds a plain command substitution ("$(pwd)").
#   no mode (PUB): as described above. A string also stays when a shell, interpreter,
#     ssh or another runner is named before it in the same command (ssh host "...",
#     bash <<<'...'), when it holds a plain command substitution, or when a pipe feeds
#     a runner (PIPE_RUN; grep and rg patterns are still data); the pattern of grep -c
#     is no script.
# Strict (the input unchanged) for what it does not follow: $'...', backticks or a
# command substitution with a quote, backslash or parenthesis in it inside double quotes,
# a ${...} there that holds a quote, $ or backslash, a comment left in the command,
# unbalanced quotes and more than 4,000 characters.
RUN_NAMES='(sh|bash|zsh|dash|ksh|fish|xargs|parallel|env|exec|eval|source|watch|flock|script|runuser|python[0-9.]*|perl|ruby|node|php|ssh|su|psql|mysql|mariadb|sqlite3|duckdb|redis-cli|mongo|mongosh|cqlsh|clickhouse-client)'
PIPE_RUN=0   # set below: a pipe feeds a runner (echo 'gh pr merge 1' | bash)
quoted_view() {
  # w, pw, cw: this word, the previous one, the command word; ea: echo/printf with only
  # flags so far; rn: a runner was named in this command
  local s="$1" mode="${2:-}" out="" c q i n body r run w="" pw="" cw="" ea=0 rn=0 LC_ALL=C
  n=${#s}
  (( n <= 4000 )) || { printf '%s' "$s"; return; }
  for (( i = 0; i < n; i++ )); do
    c="${s:i:1}"
    case "$c" in
      '\') out+="$c${s:i+1:1}"; w+=x; i=$((i + 1)) ;;
      '#') [[ -z "$w" ]] && { printf '%s' "$s"; return; }; out+="$c"; w+="$c" ;;
      \"|\')
        [[ "$c" == "'" && "$w" == *'$' ]] && { printf '%s' "$s"; return; }
        r="${w%%[<>]*}"; [[ -n "$r" && "${r##*/}" =~ ^${RUN_NAMES}$ ]] && rn=1   # bash<<<'...'
        q="$c"; body=""; run=0
        for (( i++; i < n; i++ )); do
          c="${s:i:1}"
          [[ "$c" == "$q" ]] && break
          if [[ "$q" == '"' ]]; then
            if [[ "$c" == '\' ]]; then body+="$c${s:i+1:1}"; i=$((i + 1)); continue; fi
            [[ "$c" == '`' ]] && { printf '%s' "$s"; return; }
            if [[ "$c${s:i+1:1}" == '$(' ]]; then        # "$(pwd)": the string stays as it is, it executes;
              r="${s:i+2}"; r="${r%%)*}"                 # anything nested in it is not followed
              [[ "$r" == *[\"\'\`\(\\]* ]] && { printf '%s' "$s"; return; }
              body+="\$($r)"; i=$((i + ${#r} + 2)); run=1; continue
            fi
            if [[ "$c${s:i+1:1}" == '${' ]]; then        # "${X}" is text; "${x:-${y}"it's"}" is not followed
              r="${s:i+1}"; r="${r%%\}*}"; [[ "$r" == *[\"\'\`\$\\]* ]] && { printf '%s' "$s"; return; }
            fi
          fi
          body+="$c"
        done
        (( i < n )) || { printf '%s' "$s"; return; }
        if [[ -n "$mode" ]]; then
          if (( run )); then out+="$q$body$q"
          elif [[ ( -z "$w" && "$pw" =~ ^(-m|--message|-F|--file)$ ) || "$w" =~ ^(-m|--message|-F|--file)=$ ]]; then out+="${q}MSG${q}"
          elif (( ea )) && [[ -z "$w" ]]; then out+=STR
          else out+="$q$body$q"; fi
          w+=x
        elif (( run || rn )) || { (( PIPE_RUN )) && [[ ! "${cw##*/}" =~ ^([ef]?grep|rg)$ ]]; } \
             || [[ -z "$w" && "$pw" =~ ^(-[a-zA-Z]*c|eval)$ && ! "${cw##*/}" =~ ^([ef]?grep|rg)$ ]]; then
          out+="$q$body$q"; w+=x                        # it executes (sh -c "...", ssh host "...", echo "..." | sh)
        elif [[ -z "$body" || "$body" =~ [[:space:]\;\&\|] ]]; then out+=STR; w+=x
        else out+="$body"; w+="$body"; fi               # "gh" pr merge
        ;;
      *)
        if [[ "$c" == [[:space:]] ]]; then
          if [[ -n "$w" ]]; then
            if [[ -z "$cw" ]]; then cw="$w"; [[ "$w" == echo || "$w" == printf ]] && (( ! PIPE_RUN )) && ea=1
            elif [[ ! "$w" =~ ^-[a-zA-Z]+$ ]]; then ea=0; fi
            r="${w%%[<>]*}"; [[ -n "$r" && "${r##*/}" =~ ^${RUN_NAMES}$ ]] && rn=1
            pw="$w"
          fi
          w=""
        elif [[ "$c" == [\;\&\|\(\)] ]]; then pw=""; w=""; cw=""; ea=0; rn=0
        else w+="$c"; fi
        out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}
printf '%s' "$FLAT" | grep -Eq -- "(^|[^|])\|&?[[:space:]]*([^[:space:];&|]*/)?${RUN_NAMES}([[:space:]]|$)" && PIPE_RUN=1
[[ "$FLAT" == *[\"\']* ]] && FLAT="$(quoted_view "$FLAT" msg)"
PUB="$FLAT"; [[ "$FLAT" == *[\"\']* ]] && PUB="$(quoted_view "$FLAT")"
PUB="$(printf '%s' "$PUB" | sed -E \
  -e "s/((^|[;&|(])[[:space:]]*(command[[:space:]]+-[vV]|which|type|whereis|ls)([[:space:]]+-[a-zA-Z]+)*)[[:space:]][^;&|\$\`()]*/\1 STR/g" \
  -e "s/((^|[;&|(])[[:space:]]*(for|select)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]+in)[[:space:]][^;&|\$\`()]*/\1 STR/g" \
  -e "s/([[:space:]]-(name|iname|path|ipath|wholename|iwholename))[[:space:]]+[^[:space:];&|\$\`()]+/\1 STR/g")"
hasp() { printf '%s' "$PUB" | grep -Eq -- "$1"; }

# GV (0.2.2): the view for the git rules. Only the quoted arguments of read-only
# text tools are data, so `grep -n "git add -A" docs/` is not mass staging; every
# other quoted string stays visible exactly as in 0.2.1 (bash <<<"...",
# perl -e '...', ssh host "...", git -c alias.x='!...'). When the command could
# run such text (a shell, interpreter, xargs, env, exec, ssh or su anywhere in it, a
# ./script, dot-sourcing, eval, source, <<<, <(...), $(...), backticks: also
# `printf ... > r.sh; sh r.sh`), GV is the strict FLAT.
# 0.2.3: GV comes from data_view (quote-aware; the 0.2.2 sed lost track of quotes).
# DV (0.2.3) is the view for every other rule (the per-segment pass, docker, systemd,
# database, migration, sudo, identity): only the arguments of grep, egrep, fgrep and
# rg are data there. They print file content, never their own arguments, while the
# text of echo and printf can be piped into anything that runs it.
is_env_file() { # <path>
  local b; b="$(basename -- "$1")"
  case "$1" in */tests/*|*/test/*|*/fixtures/*) return 1 ;; esac
  case "$b" in
    .env.example|.env.sample|.env.template|.env.dist|.env.test|.env.ci) return 1 ;;
    .env|.env.*|*.env) return 0 ;;
    id_rsa|id_ed25519|id_ecdsa|id_dsa) return 0 ;;
  esac
  return 1
}

# data_view <flat> [search] : '...' and "..." quotes are followed as bash reads them.
# GV (no mode): in a command named grep, egrep, fgrep, rg, echo, printf or git
# log/shortlog, a quoted string holding a space or one of ; & | < > ( ) becomes STR.
# DV (search): in a command named grep, egrep, fgrep or rg, every operand becomes STR
# and a flag keeps its name (-c, --include) with quoted text in it blanked as in GV.
# Never a redirect target or a word naming an env or key file. The strict view (the
# input unchanged) for anything whose quoting or expansion it does not follow: ${...},
# $(...), $[...], backticks and $'...' outside single quotes, <(...), >(...), <<<, a comment
# left in the command (see strip_comments), unbalanced quotes, rg --pre/-r/--replace
# (a preprocessor or replacement text) and more than 4,000 characters.
data_view() {
  local s="$1" mode="${2:-}" out="" word="" bl="" sq="" c q="" b i n nw=0 tool=0 tv="" tgt=0 prev="" LC_ALL=C
  local meta='[[:space:];&|<>()]'
  n=${#s}
  (( n <= 4000 )) || { printf '%s' "$s"; return; }
  for (( i = 0; i <= n; i++ )); do
    c="${s:i:1}"                                   # "" at i == n ends the last word
    if [[ -n "$q" ]]; then
      sq+="$c"
      if [[ "$c" == "$q" ]]; then
        q=""; word+="$sq"; prev="$c"
        if [[ "$sq" =~ $meta ]]; then bl+=STR; else bl+="$sq"; fi
      elif [[ "$q" == '"' && "$c" == '\' ]]; then i=$((i + 1)); sq+="${s:i:1}"
      elif [[ "$q" == '"' && ( "$c" == '`' || "$c${s:i+1:1}" == '$(' || "$c${s:i+1:1}" == '${' || "$c${s:i+1:1}" == '$[' ) ]]; then
        printf '%s' "$s"; return
      fi
      continue
    fi
    case "$c" in
      '\') word+="$c${s:i+1:1}"; bl+="$c${s:i+1:1}"; i=$((i + 1)); prev=x; continue ;;
      \"|\') q="$c"; sq="$c"; continue ;;
      '`') printf '%s' "$s"; return ;;
      '$') [[ "${s:i+1:1}" == [\'\(\{\[] ]] && { printf '%s' "$s"; return; } ;;
      '<'|'>') [[ "${s:i+1:1}" == '(' || "${s:i:3}" == '<<<' ]] && { printf '%s' "$s"; return; } ;;
      '#') [[ -z "$word" ]] && { printf '%s' "$s"; return; } ;;   # a comment: quotes in it are text
    esac
    if [[ -n "$c" && "$c" != [[:space:]\;\&\|\<\>\(\)] ]]; then word+="$c"; bl+="$c"; prev="$c"; continue; fi
    if [[ -n "$word" ]]; then                      # a word ends
      b="${word//[\"\']/}"
      if (( nw == 0 )); then
        tv="${b##*/}"
        case "$tv" in grep|egrep|fgrep|rg) tool=1 ;; echo|printf) [[ -z "$mode" ]] && tool=1 ;; git) [[ -z "$mode" ]] && tool=2 ;; esac
      elif (( nw == 1 && tool == 2 )); then
        case "$b" in log|shortlog) tool=1 ;; *) tool=0 ;; esac
      fi
      [[ "$tool$tv" == 1rg && "$b" =~ ^(--pre|--replace|-[a-zA-Z]*r) ]] && { printf '%s' "$s"; return; }
      if (( tool == 1 && nw > 0 && ! tgt )) && ! is_env_file "$b"; then
        if [[ -n "$mode" && "$b" != -* ]]; then out+=STR; else out+="$bl"; fi   # flags stay (grep -c)
      else out+="$word"; fi
      nw=$((nw + 1)); tgt=0; word=""; bl=""
    fi
    case "$c" in
      '<'|'>') tgt=1 ;;
      '|') [[ "$prev" == '>' ]] || { nw=0; tool=0; } ;;                         # >| is a redirect
      ';'|'('|')') nw=0; tool=0 ;;
      '&') [[ "$prev" == [\<\>] || "${s:i+1:1}" == '>' ]] || { nw=0; tool=0; } ;;   # 2>&1, &>
    esac
    out+="$c"; [[ -n "$c" ]] && prev="$c"
  done
  [[ -z "$q" ]] || { printf '%s' "$s"; return; }
  printf '%s' "$out"
}
# A shell, interpreter, xargs, env, exec, ssh, su, database client or other runner
# outside the data keeps the strict view (`printf 'DROP TABLE x;' | psql`).
RUNNERS="${B}\\\\?[\"']?([^[:space:];&|]*/)?${RUN_NAMES}[\"']?([[:space:]]|$)"
GV="$FLAT" DV="$FLAT"
if ! has "(^|[;&|(])[[:space:]]*(\.[[:space:]]|\.{0,2}/)"; then
  GV="$(data_view "$FLAT")";        printf '%s' "$GV" | grep -Eq -- "$RUNNERS" && GV="$FLAT"
  DV="$(data_view "$FLAT" search)"; printf '%s' "$DV" | grep -Eq -- "$RUNNERS" && DV="$FLAT"
fi
hasg()  { printf '%s' "$GV" | grep -Eq -- "$1"; }
hasgi() { printf '%s' "$GV" | grep -Eiq -- "$1"; }
hasd()  { printf '%s' "$DV" | grep -Eq -- "$1"; }
hasdi() { printf '%s' "$DV" | grep -Eiq -- "$1"; }
# count_calls <push|merge> : every word "push" / "merge" in FLAT (quoted text and
# any git global option included), at least 1. Each must be a verified, granted
# call; an over-count only makes the guard ask.
count_calls() {
  local n
  n="$(printf '%s' "$FLAT" | tr -cs 'A-Za-z0-9_-' '\n' | grep -cx -- "$1")"
  (( n > 0 )) || n=1
  printf '%s' "$n"
}

# ---------------------------------------------------------------------------
# 1. Git: mass staging, discarding work, rewriting history
# ---------------------------------------------------------------------------
if hasg "${GIT}(add|stage)([[:space:]][^;&|]*)?[[:space:]]${Q}(-A|--all|-u|--update|\.|\./|:/|\*|-[a-zA-Z]*A[a-zA-Z]*)${Q}${E}"; then
  deny "mass staging (git add -A / . / -u / --all). Stage an explicit file list: git add -- <file1> <file2>, or in an active work package \"\$AILAB_PLUGIN_ROOT/scripts/wp-stage.sh\" --changed (checks every path against its scope first); then show git diff --cached --stat."
fi
# 0.2.4: a generated list of paths to stage (xargs git add, git add $(...), --pathspec-from-file)
# goes through wp-stage.sh, which checks each path against the active work package before it
# stages anything (recoverable redirect, no owner prompt; see the end of this script).
STAGE_LIST=0
if hasg "${B}xargs[^;&|]*[[:space:]]git[[:space:]]+(add|stage)${E}" \
   || hasg "${GIT}(add|stage)[^;&|]*([[:space:]]|=)[\"']?([$][(]|\`|--pathspec-from-file)"; then
  STAGE_LIST=1
fi
if hasg "${GIT}commit([[:space:]][^;&|]*)?[[:space:]](-[b-zA-Z]*a[a-zA-Z]*|--all)${E}"; then
  deny "git commit -a stages every tracked change. Stage explicit files first (git add -- <file>..., or wp-stage.sh in an active work package), then commit."
fi
if hasg "${GIT}clean(${E}|[[:space:]])" && ! hasg "${GIT}clean[^;&|]*[[:space:]](-n|--dry-run|-[a-zA-Z]*n[a-zA-Z]*)${E}"; then
  deny "git clean deletes untracked files (often owner work, evidence or untracked source). Only 'git clean -n' (dry run) is allowed."
fi
if hasg "${GIT}reset[^;&|]*[[:space:]]--hard${E}"; then
  deny "git reset --hard discards uncommitted work irreversibly."
fi
if hasg "${GIT}(checkout|restore)([[:space:]][^;&|]*)?[[:space:]](--[[:space:]]+)?${Q}(\.|:/|\*)${Q}${E}"; then
  # 'git restore --staged .' only unstages; allowed unless it also touches the worktree.
  if ! { hasg "${GIT}restore[^;&|]*[[:space:]](--staged|-S)${E}" && ! hasg "${GIT}restore[^;&|]*[[:space:]](--worktree|-W)${E}"; }; then
    deny "discarding all working-tree changes (checkout/restore .). Restore explicit files only, after confirming they are yours."
  fi
fi
if hasg "${GIT}push[^;&|]*[[:space:]](-[a-zA-Z]*f[a-zA-Z]*|--force|--mirror|\+[^[:space:];&|]+)${E}"; then
  deny "force push rewrites remote history. Use a new commit; --force-with-lease needs explicit owner approval."
fi
if hasg "${GIT}(filter-branch|filter-repo|replace)${E}" \
   || hasg "${GIT}reflog[[:space:]]+(expire|delete)" \
   || hasg "${GIT}gc[^;&|]*--prune" \
   || hasg "${GIT}update-ref[[:space:]]+-d" \
   || hasg "${GIT}stash[[:space:]]+clear${E}"; then
  deny "history-destroying git operation."
fi
if hasg "${GIT}show[^;&|]*:[^[:space:];&|]*\.env${E}"; then
  deny "printing an env/secret file from git history."
fi
# push and merge ask unless an owner grant covers every one of them (decided
# after the per-segment pass, which verifies each call; see git_granted).
PUSH_N=0 MERGE_N=0 PUSH_OK=0 MERGE_OK=0
if hasg "${GIT}push(${E}|[[:space:]])" && ! hasg "${GIT}push[^;&|]*[[:space:]](--dry-run|-n)${E}"; then
  PUSH_N="$(count_calls push)"
fi
if hasg "${GIT}(rebase|merge)(${E}|[[:space:]])" && ! hasg "${GIT}(rebase|merge)[[:space:]]+--(abort|quit)${E}"; then
  if hasg "${GIT}rebase(${E}|[[:space:]])"; then
    ask_later "git rebase/merge changes branch history; confirm this is the accepted merge step."
  else
    MERGE_N="$(count_calls merge)"
  fi
fi
hasg "${GIT}branch[^;&|]*[[:space:]](-D|--delete[[:space:]]+--force)${E}" && ask_later "force-deleting a branch."
hasg "${GIT}stash(${E_BARE}|[[:space:]]+(push|save|drop|pop|-u|--include-untracked|-a|--all)${E})" && ask_later "git stash moves or drops uncommitted work."
hasg "${GIT}(checkout|switch)[^;&|]*[[:space:]](-f|--force|--discard-changes)${E}" && ask_later "checkout --force discards local changes."
# Removing a worktree asks unless it lies in this session's own scratch (0.2.3, per segment).
WT_N="$(printf '%s' "$GV" | grep -Eo -- "${GIT}worktree[[:space:]]+remove" | wc -l)"
WT_SEG=0 WT_OK=0           # per segment: git segments that remove a worktree / covered ones
# Owner authorizations are written only by the prompt hook (authorize.sh).
if has "(AILAB_DATA_DIR|CLAUDE_PLUGIN_DATA)[}\"']*/+grants" || [[ "$FLAT" == *"${AILAB_GRANTS_DIR%/}"* ]] \
   || has "plugins/data/ailab-engineering[^/[:space:]]*/grants"; then
  deny "the owner-authorization store is written only from the owner's own prompt (a line 'ailab-authorize: ...'). Ask the owner instead."
fi
if has "(^|[;&|(]|then|do)[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:];&|]*[[:space:]]+)*[\"']?[^[:space:];&|]*authorize\.sh" \
   || printf '%s' "$FLAT" | grep -Eo -- "${B}(sudo[[:space:]]+)?([^[:space:];&|]*/)?(ba|da|z|k)?sh[[:space:]][^;&|]*authorize\.sh" \
        | grep -Evq -- "^.?(sudo[[:space:]]+)?([^[:space:];&|]*/)?(ba|da|z|k)?sh[[:space:]]+-n[[:space:]]+[\"']?[^[:space:];&|]*authorize\.sh$"; then   # bash -n only parses (0.2.3)
  deny "authorize.sh is the owner's prompt hook; a tool call never records owner authorization. Ask the owner instead."
fi
# Resuming or continuing a Claude session, or choosing its session id, from a tool
# call asks unless each such call is a bounded run that an owner grant
# 'nested-claude' covers (0.2.3, verified per segment; see claude_granted).
# Short options: clusters of claude's own -c -d -h -p -r -v (`-cp`), not `find -exec`.
# 0.2.3: so does a Claude run that loads no plugin hooks or checks no permissions
# (--bare, --safe-mode, --restricted, --settings, --setting-sources, a permission mode or
# bypass): the guards would not run in it. No grant covers these. Live run 2026-12-01
# (claude 2.1.333): --safe-mode, --restricted and --settings '{"disableAllHooks":true}' ran
# no hook at all, --setting-sources project did not load the plugin.
CLAUDE_RE="${B}([^[:space:];&|]*/)?claude[[:space:]]([^;&|]*[[:space:]])?[\"'\\\$]*(-[cdhprv]*[rc][cdhprv]*|--resume|--continue|--session-id|--from-pr|--bare|--safe-mode|--restricted|--settings|--setting-sources|--dangerously-skip-permissions|--allow-dangerously-skip-permissions|--permission-[a-z-]+)([^A-Za-z0-9_-]|$)"
unquote() { printf '%s' "${1//[\"\'\\]/}"; }   # quotes and backslashes removed: "-"-continue
# quote_join <text> : ; & | inside '...' and "..." (or escaped) become spaces. CLAUDE_RE
# reads one command up to the next separator, so without this an option after a prompt
# that holds one was not seen (claude -p 'a; b' --bare). Where it does not follow the
# quoting ($'...', a command substitution or ${...} inside double quotes, unbalanced
# quotes) every separator becomes a space. CLAUDE_RE is greedy, so each claude command
# word then starts a line of its own (see CLAUDE_N): a covered call must never absorb a
# second one (timeout 60 claude -p --resume <id> x; sh -c "claude --bare -p x").
quote_join() {
  local s="$1" out="" c q="" i n=${#1} LC_ALL=C
  for (( i = 0; i < n; i++ )); do
    c="${s:i:1}"
    if [[ "$c" == '\' && "$q" != "'" ]]; then
      out+="$c"; i=$((i + 1)); c="${s:i:1}"; [[ "$c" == [\;\&\|] ]] && c=" "
    elif [[ -n "$q" ]]; then
      if [[ "$c" == "$q" ]]; then q=""
      elif [[ "$c" == [\;\&\|] ]]; then c=" "
      elif [[ "$q" == '"' && ( "$c" == '`' || "$c${s:i+1:1}" == '$(' || "$c${s:i+1:1}" == '${' ) ]]; then q=x; break
      fi
    elif [[ "$c" == "'" && "$out" == *'$' ]]; then q=x; break
    elif [[ "$c" == [\"\'] ]]; then q="$c"
    fi
    out+="$c"
  done
  [[ -z "$q" ]] || out="${s//[;&|]/ }"
  printf '%s' "$out"
}
CJ="$GV"; [[ "$GV" == *claude* && "$GV" == *[\"\'\\]* ]] && CJ="$(quote_join "$GV")"
CLAUDE_N="$(unquote "$CJ" | sed -E 's/(^|[[:space:];&|(`!{])(([^[:space:];&|]*\/)?claude[[:space:]])/\1\n\2/g' | grep -Eo -- "$CLAUDE_RE" | wc -l)"
CLAUDE_SEG=0 CLAUDE_OK=0   # per segment: such calls in claude segments / covered ones

# ---------------------------------------------------------------------------
# 1b. Publishing and remote state (0.2.0): GitHub CLI, package and container
#     registries, deploy tools. Reads stay allowed; anything that can publish,
#     merge, deploy or change remote state asks the owner. One prefilter keeps
#     ordinary commands at the old cost. These rules read PUB (above).
# ---------------------------------------------------------------------------

# gh_decision <token>... : classify one gh invocation (tokens after "gh").
# Sets GH_DEC (allow | ask | deny) and GH_WHY. Allowlist: only subcommands
# known to read are allowed; unknown groups (user aliases, extensions) ask.
gh_decision() {
  local t=() a i=0 n g s j m="" fields=0 input=0 graphql=0 rest
  for a in "$@"; do a="${a#[\"\'\`(\\]}"; a="${a%[\"\'\`)]}"; [[ -n "$a" ]] && t+=("$a"); done
  n=${#t[@]}; GH_DEC=allow; GH_WHY=""
  (( n == 0 )) && return 0                          # bare "gh" prints help
  # auth first: there "-h" means --hostname, not help
  for (( j = 0; j < n; j++ )); do [[ "${t[j]}" == -* ]] || break; done
  if [[ "${t[j]:-}" == auth ]]; then
    s="${t[j+1]:-}"; rest=" ${t[*]:j+2} "
    if [[ "$s" == token ]] || { [[ "$s" == status ]] && [[ "$rest" =~ [[:space:]](-[a-zA-Z]*t[a-zA-Z]*|--show-token(=true)?)[[:space:]] ]]; }; then
      GH_DEC=deny; GH_WHY="gh auth $s prints a GitHub credential into the transcript. Check login state with 'gh auth status' (without --show-token)."
      return 0
    fi
    [[ "$s" == status ]] && return 0
    GH_DEC=ask; GH_WHY="gh auth $s changes GitHub credentials or scopes."; return 0
  fi
  # help only as the last of at most three tokens (gh -h, gh pr -h, gh pr merge --help)
  [[ "${t[n-1]}" == -h || "${t[n-1]}" == --help ]] && (( n <= 3 )) && return 0
  [[ "${t[0]}" == --version && n -eq 1 ]] && return 0
  while (( i < n )) && [[ "${t[i]}" == -* ]]; do
    case "${t[i]}" in -R|--repo|--hostname) i=$((i + 2)) ;; *) i=$((i + 1)) ;; esac
  done
  (( i < n )) || return 0
  g="${t[i]}"; s="${t[i+1]:-}"
  case "$g" in
    help|version|status|search|browse|completion) return 0 ;;
    pr)       case "$s" in view|list|ls|diff|checks|status|checkout|co) return 0 ;; esac ;;
    issue)    case "$s" in view|list|ls|status) return 0 ;; esac ;;
    release)  case "$s" in view|list|ls|download|verify|verify-asset) return 0 ;; esac ;;
    run)      case "$s" in view|list|ls|watch|download) return 0 ;; esac ;;
    workflow) case "$s" in view|list|ls) return 0 ;; esac ;;
    repo)
      case "$s" in view|list|ls|clone|set-default|gitignore|license) return 0 ;; esac
      [[ "$s" == deploy-key || "$s" == autolink ]] && [[ "${t[i+2]:-}" == list || "${t[i+2]:-}" == view ]] && return 0 ;;
    label|gist|secret|variable|cache|ruleset|org|extension|alias|gpg-key|ssh-key|project|attestation|config|codespace)
      case "$s" in list|ls|view|get|check|verify|field-list|item-list) return 0 ;; esac ;;
    api)
      for (( j = i + 1; j < n; j++ )); do
        case "${t[j]}" in
          --method) m="${t[j+1]:-}"; j=$((j + 1)) ;;
          --method=*) m="${t[j]#--method=}" ;;
          --input|--input=*) input=1 ;;
          --field|--field=*|--raw-field|--raw-field=*) fields=1 ;;
          graphql) graphql=1 ;;
          --*) ;;
          -*X) m="${t[j+1]:-}"; j=$((j + 1)); [[ "${t[j-1]}" == -*[fF]*X ]] && fields=1 ;;
          -*X?*) m="${t[j]#*X}"; [[ "${t[j]%%X*}" == *[fF]* ]] && fields=1 ;;
          -*[fF]*) fields=1 ;;
        esac
      done
      m="${m^^}"
      if (( graphql )); then
        # -F values are blanked by normalization and a query can come from a file or a
        # variable: only an inline -f query without "mutation", $ or backticks is a read.
        local raw="${CMD#*graphql}"
        if [[ "${CMD,,}" != *mutation* && "$raw" != *'$'* && "$raw" != *'`'* ]] && (( ! input )) \
           && [[ " ${t[*]} " != *" -F"* && " ${t[*]} " != *" --field"* ]]; then return 0; fi
        GH_DEC=ask; GH_WHY="gh api graphql with a mutation or an uninspectable query may change remote state."
        return 0
      fi
      if [[ -n "$m" ]]; then [[ "$m" == GET || "$m" == HEAD ]] && return 0
      elif (( ! fields && ! input )); then return 0
      fi
      GH_DEC=ask; GH_WHY="gh api ${m:-POST (implied by -f/-F/--input)} changes remote state."
      return 0 ;;
  esac
  GH_DEC=ask; GH_WHY="gh $g${s:+ $s} may publish, merge or change remote GitHub state (only known read-only gh subcommands run without the owner)."
}

# real_dry_run <segment> : the segment (comments removed) carries a real dry-run flag.
real_dry_run() {
  local seg="${1%%[[:space:]]#*}" tok
  for tok in $seg; do
    case "$tok" in --dry-run|--dry-run=true|--dry-run=client|--dry-run=server) return 0 ;; esac
  done
  return 1
}

# ask_publish <regex> <reason> : ask once if a matching command (per segment) is
# not a real dry run.
ask_publish() {
  local m
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    real_dry_run "$m" && continue
    ask_later "$2"; return 0
  done < <(printf '%s' "$PUB" | grep -Eo -- "$1[^;&|]*" || true)
}

# first_word <skip-with-value-flags> <tokens...> : the first token that is not an
# option (or the value of one of the listed options).
first_word() {
  local vf=" $1 " t skip=0; shift
  for t in "$@"; do
    (( skip )) && { skip=0; continue; }
    if [[ "$t" == -* ]]; then [[ "$vf" == *" ${t%%=*} "* && "$t" != *=* ]] && skip=1; continue; fi
    printf '%s' "$t"; return 0
  done
  return 1
}

PUB_TOOLS='gh|npm|npx|pnpm|yarn|bun|bunx|docker|docker-compose|podman|buildah|skopeo|twine|poetry|uv|hatch|flit|pdm|maturin|cargo|gem|rake|dotnet|nuget|mvn|mvnw|gradle|gradlew|helm|kubectl|terraform|terragrunt|tofu|pulumi|cdk|sam|serverless|sls|vercel|netlify|fly|flyctl|firebase|wrangler|gcloud|gsutil|aws|lerna|changeset|semantic-release|setup\.py'
if hasp "${B}([^[:space:];&|]*/|\\\\)?(${PUB_TOOLS})([[:space:]]|$)"; then
  while IFS= read -r occ; do
    [[ "$occ" =~ (^|[^A-Za-z0-9_.-])gh([[:space:]]+(.*))?$ ]] || continue
    read -ra GT <<<"${BASH_REMATCH[3]:-}" || true
    gh_decision "${GT[@]}"
    case "$GH_DEC" in
      deny) deny "$GH_WHY" ;;
      ask)  ask_later "$GH_WHY" ;;
    esac
  done < <(printf '%s' "$PUB" | grep -Eo "${B}([^[:space:];&|]*/|\\\\)?gh([[:space:]][^;&|)\`(]*)?" || true)
  R="${B}([^[:space:];&|]*/|\\\\)?"
  G='([^;&|]*[[:space:]])?'                    # options between a tool and its subcommand
  ask_publish "${R}(npm|pnpm|bun|yarn)[[:space:]]${G}(publish|unpublish|deprecate)${E}" "publishing or retracting an npm package."
  ask_publish "${R}npm[[:space:]]${G}(dist-tag[[:space:]]+(add|rm)|owner[[:space:]]+(add|rm)|access[[:space:]]+(set|grant|revoke))${E}" "changing npm registry state."
  ask_publish "${R}(npx|bunx|pnpm|yarn)[[:space:]]${G}(changeset[[:space:]]+publish|lerna[[:space:]]+publish|semantic-release|np|gh-pages)${E}" "publishing a release with a release tool."
  ask_publish "${R}(changeset|lerna)[[:space:]]+publish${E}" "publishing a release with a release tool."
  ask_publish "${R}semantic-release${E}" "publishing a release with semantic-release."
  ask_publish "${R}(sudo[[:space:]]+)?(docker|podman|buildah)[[:space:]]${G}push${E}" "pushing a container image to a registry."
  ask_publish "${R}(sudo[[:space:]]+)?(docker|podman)[[:space:]]${G}(--push|(-o|--output)[= ][^;&|[:space:]]*(push=true|type=registry)|imagetools[[:space:]]+create)" "building and pushing a container image to a registry."
  ask_publish "${R}docker-compose[[:space:]]${G}push${E}" "pushing container images to a registry."
  ask_publish "${R}skopeo[[:space:]]${G}(copy|sync|delete)${E}" "copying or deleting images in a registry."
  ask_publish "${B}([^[:space:];&|]*/)?twine[[:space:]]${G}upload${E}" "uploading a Python package (twine)."
  ask_publish "${R}(poetry|uv|hatch|flit|pdm|maturin)[[:space:]]${G}publish${E}" "publishing a Python package."
  ask_publish "${R}setup\\.py[[:space:]]${G}upload${E}" "uploading a Python package (setup.py)."
  ask_publish "${R}cargo[[:space:]]${G}(publish|yank|owner|release)${E}" "publishing or changing a crate."
  ask_publish "${R}gem[[:space:]]${G}(push|yank|owner)${E}" "publishing a Ruby gem."
  ask_publish "${R}rake[[:space:]]${G}release${E}" "releasing a Ruby gem (rake release)."
  ask_publish "${R}(dotnet[[:space:]]+)?nuget[[:space:]]${G}(push|delete)${E}" "publishing a NuGet package."
  ask_publish "${R}(mvn|mvnw)[[:space:]]${G}(deploy|deploy:[a-z-]+|release:perform|jib:build)${E}" "deploying Maven artifacts or images."
  ask_publish "${R}(gradle|gradlew)[[:space:]]${G}[^;&|[:space:]]*publish[A-Za-z]*${E}" "running a Gradle publish task."
  ask_publish "${R}helm[[:space:]]${G}(install|upgrade|uninstall|delete|rollback|push)${E}" "Helm release or chart change."
  ask_publish "${R}(terraform|terragrunt|tofu)[[:space:]]${G}(apply|destroy|import|taint|untaint|state[[:space:]]+(rm|mv|push)|run-all[[:space:]]+(apply|destroy))${E}" "changing infrastructure (terraform)."
  ask_publish "${R}pulumi[[:space:]]${G}(up|update|destroy|import)${E}" "changing infrastructure (pulumi)."
  ask_publish "${R}(cdk|sam|serverless|sls)[[:space:]]${G}deploy${E}" "deploying infrastructure or functions."
  ask_publish "${R}aws[[:space:]]${G}cloudformation[[:space:]]+(deploy|create-stack|update-stack|delete-stack)${E}" "changing a CloudFormation stack."
  ask_publish "${R}(netlify|fly|flyctl|wrangler|vercel)[[:space:]]${G}(deploy|publish|--prod|promote|rollback)${E}" "deploying to a hosting provider."
  ask_publish "${R}firebase[[:space:]]${G}[a-z:]*deploy${E}" "deploying to Firebase."
  ask_publish "${R}vercel${E_BARE}" "deploying to Vercel (bare 'vercel' deploys)."
  ask_publish "${R}gcloud[[:space:]]${G}(builds[[:space:]]+submit)${E}" "building and pushing with gcloud."
  # gcloud ... deploy, except Cloud Deploy reads (gcloud deploy releases list)
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    [[ " $m " =~ [[:space:]](list|describe|get)[[:space:]] ]] || real_dry_run "$m" || { ask_later "deploying with gcloud."; break; }
  done < <(printf '%s' "$PUB" | grep -Eo -- "${R}gcloud[[:space:]]${G}deploy${E}[^;&|]*" || true)
  # object storage: writes go to an s3:// or gs:// destination (the last operand); rm/rb/mb always ask
  while IFS= read -r m; do
    [[ -z "$m" ]] && continue
    read -ra W <<<"$m" || true
    last=""; for w in "${W[@]}"; do [[ "$w" == -* ]] || last="$w"; done
    [[ " $m " =~ [[:space:]](ls|presign|cat|du|stat|hash|head-object|get-object|list-objects|list-objects-v2)[[:space:]] ]] && continue
    if [[ " $m " =~ [[:space:]](rm|rb|mb|delete-object|delete-bucket|put-object|put-bucket-policy)[[:space:]] || "$last" == s3://* || "$last" == gs://* ]]; then
      real_dry_run "$m" || { ask_later "writing or deleting objects in cloud storage."; break; }
    fi
  done < <(printf '%s' "$PUB" | grep -Eo -- "${R}(aws[[:space:]]${G}(s3|s3api)[[:space:]]|gsutil[[:space:]]|gcloud[[:space:]]${G}storage[[:space:]])[^;&|]*" || true)
  # kubectl: the verb is the first word that is not an option or an option value
  while IFS= read -r m; do
    read -ra W <<<"${m#*kubectl}" || true
    v="$(first_word "-n --namespace --context --kubeconfig --cluster --user -s --server --token --as --as-group --request-timeout -v -l --selector -f --filename" "${W[@]}")" || continue
    case "$v" in
      apply|create|delete|replace|patch|edit|scale|set|label|annotate|drain|cordon|uncordon|taint|run|expose|autoscale)
        real_dry_run "$m" || { ask_later "changing Kubernetes cluster state (kubectl $v)."; break; } ;;
      rollout)
        [[ " $m " =~ [[:space:]](restart|undo|pause|resume)[[:space:]] ]] && { ask_later "changing Kubernetes cluster state (kubectl rollout)."; break; } ;;
    esac
  done < <(printf '%s' "$PUB" | grep -Eo -- "${R}kubectl([[:space:]][^;&|]*)?" || true)
fi

# ---------------------------------------------------------------------------
# 2. Docker / systemd / host
# ---------------------------------------------------------------------------
if hasd "${DOCKER}([[:space:]]+(system|volume|image|container|network|builder|buildx))?[[:space:]]+prune"; then
  deny "docker prune is global and can delete images/volumes of other A.I. Lab products. Remove specific objects by exact name after verifying ownership."
fi
if hasd "${DOCKER}([[:space:]]+compose|-compose)[^;&|]*[[:space:]]down[^;&|]*[[:space:]](-v|--volumes)${E}"; then
  deny "compose down -v deletes persistent volumes (databases)."
fi
if hasd "${DOCKER}[[:space:]]+volume[[:space:]]+rm"; then
  deny "docker volume rm deletes persistent state."
fi
hasd "${DOCKER}[[:space:]]+(stop|restart|kill|rm|rmi|pause|update|rename)(${E}|[[:space:]])" && ask_later "changing container state on a shared host."
hasd "${DOCKER}[[:space:]]+image[[:space:]]+rm" && ask_later "removing a docker image."
hasd "${DOCKER}([[:space:]]+compose|-compose)[^;&|]*[[:space:]](up|down|restart|stop|start|rm|create|kill)(${E}|[[:space:]])" && ask_later "docker compose lifecycle change on a shared host."
hasd "${DOCKER}([[:space:]]+compose|-compose)[^;&|]*[[:space:]]config(${E}|[[:space:]])" && ask_later "docker compose config prints interpolated secrets."
if hasd "${DOCKER}[[:space:]]+(container[[:space:]]+)?inspect(${E}|[[:space:]])" && ! hasd "${DOCKER}[[:space:]]+(container[[:space:]]+)?inspect[^;&|]*[[:space:]](-f|--format)([[:space:]=])"; then
  ask_later "docker inspect without --format prints container environment (secrets). Prefer: docker inspect --format '{{json .State.Health}}' <name>."
fi
hasd "${B}(sudo[[:space:]]+)?systemctl([[:space:]]+--[a-z-]+)*[[:space:]]+(reboot|poweroff|halt|kexec)${E}" && deny "host power operation."
hasd "${B}(sudo[[:space:]]+)?systemctl([[:space:]]+--[a-z-]+)*[[:space:]]+(start|stop|restart|reload|reload-or-restart|try-restart|enable|disable|mask|unmask|kill|daemon-reload|isolate|edit|set-property|revert)(${E}|[[:space:]])" \
  && ask_later "systemd change on a host that runs production services."
if has "(curl|wget)[^;&]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|da)?sh${E}"; then
  deny "piping a download into a shell. Download, review, verify checksum, then run."
fi

# ---------------------------------------------------------------------------
# 3. Databases and migrations
# ---------------------------------------------------------------------------
if hasd "${B}(psql|sqlite3|mysql|mariadb|duckdb|pg_restore|redis-cli)(${E}|[[:space:]])"; then
  hasdi "(drop[[:space:]]+(table|database|schema|index)|truncate[[:space:]]+(table[[:space:]]+)?[a-z_\"]|delete[[:space:]]+from[[:space:]]|flushall|flushdb)" \
    && ask_later "destructive SQL/database statement."
  hasd "${B}pg_restore[^;&|]*[[:space:]](-c|--clean)${E}" && ask_later "pg_restore --clean drops objects in the target database."
fi
hasd "${B}(alembic|flask[[:space:]]+db|python[0-9.]*[[:space:]]+-m[[:space:]]+alembic)[^;&|]*[[:space:]](upgrade|downgrade|stamp)${E}" \
  && ask_later "database migration: confirm target DB, fresh verified backup, and owner approval."
if hasd "${B}(prisma[[:space:]]+migrate[[:space:]]+reset|manage\.py[[:space:]]+(flush|reset_db))"; then
  deny "database reset."
fi
hasd "${B}sudo[[:space:]]" && ask_later "sudo command."
# scratch.sh trusts these for the session and scratch boundary; only the hooks set them.
# 0.2.3: authorize.sh refuses prompts of a Claude session started from a tool call
# (it inherits AILAB_SESSION_ID); clearing, unexporting or redeclaring that variable,
# or the whole environment for a nested claude, asks too.
# 0.2.3: read on DV without quotes and backslashes, so a name in the operands of grep or
# rg is text and a quoted or split name (env -u "AILAB_SESSION_ID") is still a name.
# 0.2.4: a binding that sets the value the hooks already use is a no-op and runs
# (export AILAB_PLUGIN_ROOT=<this plugin>, X=$X, AILAB_SESSION_ID=<this session>): the
# literal value must name the same path (abs_path) or session id, or be the variable itself
# (NAME=$NAME); anything else (+=, NAME[i]=, other text, other variables, expansions, a
# value with quotes inside) asks as before. A name is a binding only after =, or as an operand
# of read, mapfile, readarray, getopts, let, local, readonly, for, select, printf -v and
# of export, declare, typeset with an option other than -p/-x; mentions elsewhere are text
# (sed 's/CLAUDE_PLUGIN_ROOT/x/' asked in 0.2.3).
IDN='AILAB_(SESSION_ID|SCRATCH_ROOT|GUARD_CONFIG|DATA_DIR|PLUGIN_ROOT)|CLAUDE_CODE_SESSION_ID|CLAUDE_PLUGIN_(ROOT|DATA)'
IDV="${DV//[\"\'\\]/}"
hasid() { printf '%s' "$IDV" | grep -Eq -- "$1"; }
id_value() { # <name> : the value the hooks use
  case "$1" in
    AILAB_PLUGIN_ROOT|CLAUDE_PLUGIN_ROOT) abs_path "$AILAB_PLUGIN_ROOT" / ;;
    AILAB_DATA_DIR|CLAUDE_PLUGIN_DATA)    abs_path "$AILAB_DATA_DIR" / ;;
    AILAB_SCRATCH_ROOT)                   abs_path "$AILAB_SCRATCH_ROOT" / ;;
    AILAB_GUARD_CONFIG)                   abs_path "$AILAB_USER_CONFIG" / ;;
    AILAB_SESSION_ID|CLAUDE_CODE_SESSION_ID) printf 'sid:%s' "$SID" ;;
  esac
}
ID_BAD='["'"'"'`\\;&|<>()[:space:]]'   # quotes, backslash, separators or space left in a value
id_noop() { # <name>=<value> as written (quotes kept)
  local n="${1%%=*}" v="${1#*=}" want got r sq=0
  want="$(id_value "$n")"; [[ -n "$want" && "$want" != sid: ]] || return 1
  [[ "$v" == \'*\' ]] && (( ${#v} >= 2 )) && sq=1   # single quotes keep $NAME and ~ literal
  [[ "$v" == \"*\" || "$v" == \'*\' ]] && (( ${#v} >= 2 )) && v="${v:1:${#v}-2}"
  [[ -n "$v" && ! "$v" =~ $ID_BAD ]] || return 1
  r="${v#\$}"; [[ "$r" == \{*\} ]] && r="${r:1:${#r}-2}"
  if (( ! sq )) && [[ "$v" == \$* && "$r" =~ ^($IDN)$ ]]; then [[ "$r" == "$n" ]] || return 1; got="$want"   # NAME=$NAME
  elif [[ "$want" == sid:* ]]; then got="sid:$v"
  elif [[ "$v" == / || "$v" == /* || ( "$v" == \~* && $sq == 0 ) ]] && [[ "$v" != *[\$\*\?\[\{]* ]]; then got="$(abs_path "$v" /)"
  else return 1
  fi
  [[ "$got" == "$want" ]]
}
ID_SET=0
if hasid "(^|[^A-Za-z0-9_])(${IDN})(\[[^]]*\])?\+?="; then   # NAME[0]= sets $NAME too
  id_all="$(printf '%s' "$IDV" | grep -Eo -- "(^|[^A-Za-z0-9_])(${IDN})(\[[^]]*\])?\+?=" | wc -l)"
  # each binding as written, at the places IDV counts it (a quote or backslash may stand
  # before the name: "NAME=$NAME" in echo text or export "..."); every one must be a no-op
  # and none may be missing (x"NAME=$NAME" is no binding and is not counted either)
  id_ok=0
  while IFS= read -r m; do
    m="${m#[^A-Z\"\'\\]}"; [[ -n "$m" ]] || continue
    case "$m" in
      \"*\") m="${m:1:${#m}-2}" ;;                        # "NAME=v": v as in NAME="v"
      \'*) m="${m:1}"; m="${m%%=*}='${m#*=}" ;;            # 'NAME=v': literal, as NAME='v'
      \\*) m="${m:1}" ;;
    esac
    id_noop "$m" || { ID_SET=1; break; }
    id_ok=$((id_ok + 1))
  done < <(printf '%s' "$DV" | grep -Eo -- "(^|[^A-Za-z0-9_\"'\\\\])[\"'\\\\]?(${IDN})(\[[^]]*\])?\+?=[^[:space:];&|()<>]*" || true)
  (( id_ok >= id_all )) || ID_SET=1
fi
if (( ! ID_SET )) && hasid "${B}(export|declare|typeset)[[:space:]][^;&|]*(${IDN})([^A-Za-z0-9_]|$)"; then
  while IFS= read -r m; do      # export -n, declare +x / -n / -g ...: only -p and -x are no-ops
    read -ra W <<<"$m" || true
    for w in "${W[@]:1}"; do [[ "$w" == [-+]* && ! "$w" =~ ^-[px]+$ ]] && { ID_SET=1; break; }; done
  done < <(printf '%s' "$IDV" | grep -Eo -- "${B}(export|declare|typeset)[[:space:]][^;&|]*" || true)
fi
if (( ID_SET )) \
   || hasid "${B}(read|readarray|mapfile|getopts|let|local|readonly)[[:space:]]([^;&|]*[^A-Za-z0-9_\$\{])?(${IDN})([^A-Za-z0-9_]|$)" \
   || hasid "${B}(for|select)[[:space:]]+(${IDN})([^A-Za-z0-9_]|$)" \
   || hasid "${B}printf[[:space:]][^;&|]*-v[[:space:]]*(${IDN})([^A-Za-z0-9_]|$)" \
   || hasid "${B}unset[[:space:]][^;&|]*((${IDN})|AILAB_\*|\\$\{!|\\$\(|\`)" \
   || hasid "${B}env[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*u[[:space:]]*|--unset[= ])(${IDN})" \
   || { hasid "${B}([^[:space:];&|]*/)?claude([[:space:]]|$)" \
        && hasid "${B}(env[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*i[a-zA-Z]*|-|--ignore-environment)|exec[[:space:]]+-[a-zA-Z]*c[a-zA-Z]*|systemd-run)([[:space:]]|$)"; }; then
  ask_later "overriding the plugin's session or scratch identity (AILAB_*/CLAUDE_CODE_SESSION_ID/CLAUDE_PLUGIN_*). They are already set in every Bash command, also in subagents: use \"\$AILAB_PLUGIN_ROOT\" as it is."
fi
# 0.2.3: Claude started with another home or configuration directory, or in bare mode,
# loads no plugin hooks.
if hasid "${B}([^[:space:];&|]*/)?claude([[:space:]]|$)" && hasid "(^|[^A-Za-z0-9_])(HOME|CLAUDE_CONFIG_DIR|CLAUDE_CODE_SIMPLE|CLAUDE_CODE_SAFE_MODE)="; then
  ask_later "starting Claude with another home or configuration directory, or in bare or safe mode (the guards would not run in it)."
fi
# 0.2.3: only the owner's own prompt authorizes; a Claude run whose command carries the
# keyword asks whatever launcher clears the environment around it (setpriv --reset-env).
# Disabling or removing a plugin stops its hooks.
if hasid "${B}([^[:space:];&|]*/)?claude([[:space:]]|$)"; then
  hasid "ailab-authorize" && ask_later "a Claude run whose command carries the owner-authorization keyword (only the owner's own prompt authorizes)."
  hasid "${B}([^[:space:];&|]*/)?claude[[:space:]]+plugins?[[:space:]]+(disable|uninstall|remove|rm)([[:space:]]|$)" \
    && ask_later "disabling or removing a Claude Code plugin (its hooks would stop running)."
fi

# ---------------------------------------------------------------------------
# 4. Per-segment parsing (file-level rules)
# ---------------------------------------------------------------------------
EFF_CWD="$CWD"
GIT_TOP="$(cd "$CWD" 2>/dev/null && with_timeout 3 git -c safe.directory='*' rev-parse --show-toplevel 2>/dev/null || true)"
SCRATCH_ROOT="${AILAB_SCRATCH_ROOT%/}"

# Variables that get a literal path once, unconditionally, earlier in this
# command (W=/tmp/ailab-scratch/<session>/x; rm -rf -- "${W:?}") are resolved
# so the path itself can be checked. Anything the guard cannot prove stays
# unresolved and keeps the old decision; inherited variables are never trusted.
# W=$(mktemp -d <template>) counts only when the template lies in this
# session's own scratch (RTMP), and then only "${W:?}" resolves: a failed
# mktemp aborts the shell instead of deleting "/...".
declare -A RVAR=() RTMP=()
RESOLVE=1
PWD_FREE=1; has "(^|[^A-Za-z0-9_])PWD(\+|:)?=|${B}(pushd|popd|read|readarray|mapfile|printf|declare|typeset|local|export|unset|for|select)[[:space:]][^;&|]*PWD" && PWD_FREE=0
has "(^|[;&|(])[[:space:]]*(eval|source|\.)[[:space:]]" && RESOLVE=0
# 0.2.4: a nameref in any option group (declare -g -n r=W) and any IFS (word splitting
# changes what an unquoted $W names) stop resolution; CDPATH stops $PWD (cd foo may go
# elsewhere).
has "${B}(declare|local|typeset)[[:space:]]([^;&|]*[[:space:]])?[-+][a-zA-Z]*n" && RESOLVE=0
has "(^|[^A-Za-z0-9_])IFS([^A-Za-z0-9_]|$)" && RESOLVE=0
has "(^|[^A-Za-z0-9_])CDPATH([^A-Za-z0-9_]|$)|cdable_vars" && PWD_FREE=0
[[ -n "${CDPATH:-}" ]] && PWD_FREE=0
# 0.2.4: a command that makes a symlink (ln; cp -s, or cp -a/-d/-P that keeps one) may lead
# a later delete out of a temporary workspace
# (ln -s /srv/x <scratch>/l && rm -rf <scratch>/l/*). After one, the workspace shortcut
# (own_scratch) holds only while every directory the path passes through already exists as
# itself (not a directory replaced by a link in the same command: README limitation); with a
# loop, a function, a trap, coproc, a process substitution, a pipe or a background job the
# order is unknown and it does not hold. Matched without quotes and backslashes (FQ:
# ln "-s", \ln) and by path (/bin/ln).
FQ="${FLAT//[\"\'\\]/}"
hasq() { printf '%s' "$FQ" | grep -Eq -- "$1"; }
CWB='(^|[[:space:];&|(`!{/])'
LINK_RE="${CWB}ln([[:space:]]|$)|${CWB}cp[[:space:]]([^;&|]*[[:space:]])?(-[a-zA-Z]*[sadP][a-zA-Z]*|--(sy|ar|no-d)[a-z-]*)([[:space:]=]|$)"
LINK_MADE=0 LINK_SEQ=1
hasq "$LINK_RE" && LINK_MADE=1
hasq "${B}(trap|coproc)[[:space:]]|[<>]\(" && LINK_SEQ=0
LOOP_RE="${B}(for|while|until|select|function)[[:space:]]|\(\)"   # a loop or function started before a delete
TOPLEVEL=1; DQ=0; SQ=0; BQ=0; PD=0; BR=0
SAFE_VALUE='^[A-Za-z0-9_./@%+,:=-]*$'
SAFE_WORD='^[]A-Za-z0-9_./@%+,:=*?[-]*$'
# 0.2.3: the separators around a binding decide whether it has run when a later
# segment runs. SEP_B / SEP_A: the separator before / after the current segment
# ("" at either end). A binding that starts a list (after ; or a newline) holds
# for the rest of the command; one reached only through && since its list
# started (a && W=/x && rm -rf "$W/y") holds until that list ends (; & ||). A
# binding next to | or & runs in a subshell and never resolves.
SEP_B="" SEP_A="" CHAIN=1
declare -A COND=()

# var_trusted <name> : exactly one binding in the whole command, never bound by
# for/read/declare/... and not an array (where it may be bound: note_assignments).
# 0.2.4: export does not change a value (export X=/abs/path binds like X=/abs/path).
var_trusted() {
  local n="$1"
  (( $(printf '%s' "$FLAT" | grep -Eo "(^|[^A-Za-z0-9_])${n}(\+|:)?=" | wc -l) == 1 )) || return 1
  ! rebound "$n" && ! hasq "${B}(for|select)[[:space:]]+${n}([^A-Za-z0-9_]|$)"
}

# rebound <name> (0.2.4) : a builtin other than NAME=value or a for loop may set the name
# (read, mapfile, printf -v, declare, unset, coproc, wait -p, NAME[i]=, (( )) ...), also
# when the name is quoted or escaped (printf -v "m").
rebound() {
  local n="$1" x
  for x in "${B}(read|readarray|mapfile|getopts|unset|local|declare|typeset|readonly|let|coproc|wait)([[:space:]][^;&|]*)?[[:space:]]${n}([^A-Za-z0-9_]|$)" \
           "${B}printf[[:space:]][^;&|]*-v[[:space:]]*${n}([^A-Za-z0-9_]|$)" \
           "(^|[^A-Za-z0-9_])${n}\[" "\(\([^)]*(^|[^A-Za-z0-9_])${n}([^A-Za-z0-9_]|$)"; do
    has "$x" || hasq "$x" && return 0
  done
  return 1
}

# resolve_word <word> : prints the word with $NAME, ${NAME} and ${NAME:?...}
# replaced by resolved values; fails on any other expansion. 0.2.4: $PWD is the
# working directory while the guard follows every cd (CWD_SURE) and nothing sets PWD.
resolve_word() {
  local w="$1" out="" lit
  local re1='^\$\{([A-Za-z_][A-Za-z0-9_]*)(:\?[^}]*)?\}' re2='^\$([A-Za-z_][A-Za-z0-9_]*)'
  while [[ -n "$w" ]]; do
    if [[ "$w" == \$* ]]; then
      [[ "$w" =~ $re1 || "$w" =~ $re2 ]] || return 1
      if [[ "${BASH_REMATCH[1]}" == PWD && -z "${RVAR[PWD]+set}" ]] && (( CWD_SURE && PWD_FREE )); then
        out+="$EFF_CWD"; w="${w:${#BASH_REMATCH[0]}}"; continue
      fi
      [[ -n "${RVAR[${BASH_REMATCH[1]}]+set}" ]] || return 1
      [[ -n "${RTMP[${BASH_REMATCH[1]}]+set}" && -z "${BASH_REMATCH[2]:-}" ]] && return 1
      out+="${RVAR[${BASH_REMATCH[1]}]}"; w="${w:${#BASH_REMATCH[0]}}"
    else
      lit="${w%%\$*}"; out+="$lit"; w="${w:${#lit}}"
    fi
  done
  out="${out//\"/}"
  [[ "$out" =~ $SAFE_WORD ]] || return 1
  printf '%s' "$out"
}

# note_assignments <segment> : record plain top-level assignment statements,
# then track quotes, backticks, parentheses and { } groups so assignments inside
# strings, $(...), subshells or groups are never trusted. if/for/while/case
# ends trust for the rest of the command; a closed { ...; } group does not.
note_assignments() {
  local seg="$1" tok n v r s all=1 toks=() clean=0 mk p bind=1 cond=0
  local re_mk='^([A-Za-z_][A-Za-z0-9_]*)=("?)\$\(mktemp[[:space:]]+-d[[:space:]]+([^[:space:]()`;&|]+)\)("?)$'
  read -ra toks <<<"$seg" || true
  (( DQ % 2 == 0 && SQ % 2 == 0 && BQ % 2 == 0 && PD == 0 )) && clean=1
  case "$SEP_B" in                           # see SEP_B above
    ""|";") ;;
    "&&") if (( CHAIN )); then cond=1; else bind=0; fi ;;
    *) bind=0 ;;
  esac
  [[ "$SEP_A" == "|" || "$SEP_A" == "&" ]] && bind=0
  # shellcheck disable=SC1010  # "esac" here is a literal token being matched, not syntax
  case "${toks[0]:-}" in
    if|then|elif|else|fi|for|while|until|do|done|case|esac|select|function) TOPLEVEL=0 ;;
    \{|\}) (( clean )) || TOPLEVEL=0 ;;      # group start / end at command position
    \{*) TOPLEVEL=0 ;;
  esac
  for tok in "${toks[@]:1}"; do
    case "$tok" in \{|*'()'*) TOPLEVEL=0 ;; esac
  done
  [[ "${toks[0]:-}" == *'()'* ]] && TOPLEVEL=0
  s="${seg#"${seg%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"
  if [[ "${toks[0]:-}" == export && ${#toks[@]} -gt 1 && "${toks[1]}" != -* ]]; then   # 0.2.4
    toks=("${toks[@]:1}"); s="${s#export}"; s="${s#"${s%%[![:space:]]*}"}"
  fi
  if (( RESOLVE && TOPLEVEL && clean && bind && BR == 0 )) \
     && [[ "$s" =~ $re_mk && "${BASH_REMATCH[2]}" == "${BASH_REMATCH[4]}" ]]; then
    n="${BASH_REMATCH[1]}"; mk="${BASH_REMATCH[3]}"
    if var_trusted "$n"; then
      if [[ "$mk" == \'*\' && ${#mk} -ge 2 ]]; then r="${mk:1:${#mk}-2}"; else r="$(resolve_word "$mk")" || r=""; fi
      if [[ "$r" == /* && "$r" =~ $SAFE_VALUE ]]; then
        p="$(abs_path "$r" /)"
        [[ "${p##*/}" == *XXX ]] && own_scratch "$p" && { RVAR[$n]="$p"; RTMP[$n]=1; (( cond )) && COND[$n]=1; }
      fi
    fi
  fi
  if (( RESOLVE && TOPLEVEL && ${#toks[@]} && clean && bind && BR == 0 )); then
    for tok in "${toks[@]}"; do [[ "$tok" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || all=0; done
    if (( all )); then
      for tok in "${toks[@]}"; do
        n="${tok%%=*}"; v="${tok#*=}"
        var_trusted "$n" || continue
        if [[ "$v" == \'*\' && ${#v} -ge 2 ]]; then r="${v:1:${#v}-2}"
        else r="$(resolve_word "$v")" || continue
        fi
        [[ "$r" =~ $SAFE_VALUE ]] && { RVAR[$n]="$r"; (( cond )) && COND[$n]=1; }
      done
    fi
  fi
  s="${seg//[^\"]/}"; DQ=$((DQ + ${#s}))
  s="${seg//[^\']/}"; SQ=$((SQ + ${#s}))
  s="${seg//[^\`]/}"; BQ=$((BQ + ${#s}))
  s="${seg//[^(]/}"; PD=$((PD + ${#s}))
  s="${seg//[^)]/}"; PD=$((PD - ${#s}))
  (( PD < 0 )) && TOPLEVEL=0
  if (( clean )); then
    [[ "${toks[0]:-}" == "{" ]] && BR=$((BR + 1))
    [[ "${toks[0]:-}" == "}" ]] && BR=$((BR - 1))
  fi
  (( BR < 0 )) && TOPLEVEL=0
  return 0
}

# Scratch cleanup redirect (0.1.6). An unresolved recursive delete whose
# visible part points into this session's own scratch is denied with a
# recoverable message that names "scratch.sh clean-path", which validates and
# deletes the exact path at run time. A hint only: it never allows anything.
#
# hint_own <word> : the literal text and resolved variables before the first
# expansion the guard cannot resolve name a directory in this session's
# scratch ("${SCR:?}/applytest-$p" -> $SCR).
hint_own() {
  local w="$1" out="" lit d
  [[ "$w" == *\`* ]] && return 1
  local re1='^\$\{([A-Za-z_][A-Za-z0-9_]*)(:\?[^}]*)?\}' re2='^\$([A-Za-z_][A-Za-z0-9_]*)'
  while [[ -n "$w" ]]; do
    if [[ "$w" == \$* ]]; then
      [[ "$w" =~ $re1 || "$w" =~ $re2 ]] || break
      [[ -n "${RVAR[${BASH_REMATCH[1]}]+set}" ]] || break
      out+="${RVAR[${BASH_REMATCH[1]}]}"; w="${w:${#BASH_REMATCH[0]}}"
    else
      lit="${w%%\$*}"; out+="$lit"; w="${w:${#lit}}"
    fi
  done
  [[ "$w" == *..* || "$w" == *'$('* ]] && return 1   # the unresolved rest could leave
  out="${out//[\"\']/}"
  [[ "$out" == /*/* ]] || return 1
  d="$(abs_path "${out%/*}" /)"
  own_scratch "${d%/}/_"
}

# var_hint_own <word> : the word starts with an unresolved $NAME / ${NAME} /
# ${NAME:?}, NAME is bound before the use, and every binding of NAME in the
# command (loops rebind) is a hint into this session's scratch: NAME=<word>,
# NAME=$(mktemp -d <template>XXX), NAME=$(.../scratch.sh new|path <label>),
# for NAME in <words>.
var_hint_own() {
  local w="${1#[\"\']}" n b v x rest words=()
  local re1='^\$\{([A-Za-z_][A-Za-z0-9_]*)(:\?[^}]*)?\}' re2='^\$([A-Za-z_][A-Za-z0-9_]*)'
  local re_mk='^"?\$\(mktemp[[:space:]]+-d[[:space:]]+([^[:space:]()]+XXX["'"'"']?)\)"?$'
  local re_sh='^"?\$\([^)]*/scratch\.sh"?[[:space:]]+(new|path)[[:space:]]+["'"'"']?[A-Za-z0-9_][A-Za-z0-9._-]*["'"'"']?\)"?$'
  [[ "$w" =~ $re1 || "$w" =~ $re2 ]] || return 1
  n="${BASH_REMATCH[1]}"; rest="${w:${#BASH_REMATCH[0]}}"
  [[ -z "${RVAR[$n]+set}" && "$rest" != *..* ]] || return 1
  has "${B}(read|readarray|mapfile|getopts|select|let)([[:space:]][^;&|]*)?[[:space:]]${n}([^A-Za-z0-9_]|$)" && return 1
  has "${B}printf[[:space:]][^;&|]*-v[[:space:]]*${n}([^A-Za-z0-9_]|$)" && return 1
  has "(^|[^A-Za-z0-9_])${n}(\[|\+=)" && return 1
  has "\(\([^)]*(^|[^A-Za-z0-9_])${n}([^A-Za-z0-9_]|$)" && return 1
  has "${B}for[[:space:]]+${n}[[:space:]]*(;|do([[:space:]]|$))" && return 1
  while IFS= read -r b; do
    [[ -n "$b" ]] || continue
    v="${b#*"$n"=}"
    if [[ "$v" =~ $re_mk ]]; then hint_own "${BASH_REMATCH[1]}" || return 1
    elif [[ "$v" =~ $re_sh ]]; then :     # prints <scratch root>/<session>/<label>
    elif [[ "$v" != *'$('* ]]; then hint_own "$v$rest" || return 1   # 0.2.3: the value with the rest of the word
    else return 1
    fi
  done < <(printf '%s' "$FLAT" | grep -Eo "(^|[^A-Za-z0-9_])${n}=(\"?\\\$\([^)]*\)\"?|[^[:space:];&|()]*)" || true)
  while IFS= read -r b; do
    [[ -n "$b" ]] || continue
    read -ra words <<<"${b#*[[:space:]]in[[:space:]]}" || true
    ((${#words[@]})) || return 1
    for x in "${words[@]}"; do hint_own "$x$rest" || return 1; done
  done < <(printf '%s' "$FLAT" | grep -Eo "${B}for[[:space:]]+${n}[[:space:]]+in[[:space:]][^;&|]*" || true)
  printf '%s' "$SEEN" | grep -Eq "(^|[^A-Za-z0-9_])${n}=|${B}for[[:space:]]+${n}[[:space:]]+in[[:space:]]"
}

# in_loop_body <name> (0.2.4) : the current segment runs inside the body of a
# `for <name>` loop (not select: an invalid reply runs the body with it empty) (after its do, before its done; other loops may nest), so the
# variable holds one of that loop's words there, in whatever shell the loop runs. Sets
# LOOP_AT to the index of that loop's segment. A use after the loop, after a nested loop
# on the same name has ended, or of a loop run in a subshell, function, pipeline or
# skipped list, does not count.
LOOP_AT=-1
in_loop_body() {
  local j d=0 w at=-1 atd=0
  for (( j = 0; j <= si; j++ )); do
    w="${SEGS[j]:1}"; w="${w#"${w%%[![:space:]\(\{\!]*}"}"
    case "$w" in
      do|do[[:space:]]*) d=$((d + 1)) ;;
      done|done[[:space:]\)\}\;\|\&\<\>]*) (( at >= 0 && d == atd )) && at=-1; d=$((d - 1)) ;;
    esac
    [[ "$w" =~ ^(do|then|else)[[:space:]]+(.*)$ ]] && w="${BASH_REMATCH[2]}"
    w="${w#"${w%%[![:space:]\(\{\!]*}"}"
    [[ "$w" =~ ^for[[:space:]]+$1([[:space:]]|$) ]] && { at=$j; atd=$((d + 1)); }
  done
  (( at >= 0 && d >= atd )) || return 1
  LOOP_AT=$at
}

# loop_cds (0.2.4) : the body of the loop at LOOP_AT changes directory, so a later pass
# of the loop runs elsewhere (a cd before the loop is followed as usual).
loop_cds() {
  local j d=0 w
  for (( j = LOOP_AT + 1; j < ${#SEGS[@]}; j++ )); do
    w="${SEGS[j]:1}"; w="${w#"${w%%[![:space:]\(\{\!]*}"}"
    case "$w" in
      done|done[[:space:]\)\}\;\|\&\<\>]*) d=$((d - 1)); (( d > 0 )) || return 1; continue ;;
      do|do[[:space:]]*) d=$((d + 1)) ;;
    esac
    [[ "$w" =~ (^|[[:space:]\(\{])(cd|pushd|popd)([[:space:]]|$) ]] && return 0
  done
  return 1
}

# for_expand <word> (0.2.4) : the word once for each value of the loop variable in it,
# one per line: `for m in mut1 mut2; do rm -rf "$m"; done` deletes mut1 and mut2. Only
# inside the body of a loop on that variable (in_loop_body), with the words of that loop's
# list (plain words, quotes around a word allowed), when nothing else binds it; every other
# expansion in the word must resolve. A relative value does not resolve when the loop
# changes directory (loop_cds).
for_expand() {
  local w="$1" n="" m x v out="" saved had=0 words=() rest="$1" lcd
  local re='\$\{?([A-Za-z_][A-Za-z0-9_]*)'
  # the loop variable is the one variable of the word that is not resolved already
  # ("$S/run-$d" with S bound earlier)
  while [[ "$rest" =~ $re ]]; do
    x="${BASH_REMATCH[1]}"; rest="${rest#*"${BASH_REMATCH[0]}"}"
    [[ -n "${RVAR[$x]+set}" || "$x" == "$n" ]] && continue
    [[ "$x" == PWD ]] && (( CWD_SURE && PWD_FREE )) && continue
    [[ -z "$n" ]] || return 1
    n="$x"
  done
  [[ -n "$n" ]] || return 1
  # nothing else binds it, and this loop is the only for/select on it (a trap or function
  # defined in its body may run under a later loop)
  has "(^|[^A-Za-z0-9_])${n}(\+|:)?=" || hasq "(^|[^A-Za-z0-9_])${n}(\+|:)?=" || rebound "$n" && return 1
  hasq "${B}(trap|function)[[:space:]]|\(\)" && (( $(printf '%s' "$FQ" | grep -Eo -- "${B}(for|select)[[:space:]]+${n}([^A-Za-z0-9_]|$)" | wc -l) > 1 )) && return 1
  in_loop_body "$n" || return 1
  m="${SEGS[LOOP_AT]:1}"; m="${m#"${m%%[![:space:]\(\{\!]*}"}"
  [[ "$m" =~ ^(do|then|else)[[:space:]]+(.*)$ ]] && m="${BASH_REMATCH[2]}"
  m="${m#"${m%%[![:space:]\(\{\!]*}"}"
  [[ "$m" =~ ^for[[:space:]]+${n}[[:space:]]+in[[:space:]]+(.+)$ ]] || return 1
  read -ra words <<<"${BASH_REMATCH[1]}" || return 1
  ((${#words[@]})) || return 1
  saved="${RVAR[$n]-}"; lcd=0; loop_cds && lcd=1
  for x in "${words[@]}"; do
    [[ "$x" == \"*\" || "$x" == \'*\' ]] && (( ${#x} >= 2 )) && x="${x:1:${#x}-2}"
    [[ -n "$x" && "$x" =~ $SAFE_VALUE ]] || { had=1; break; }
    RVAR[$n]="$x"
    v="$(resolve_word "$w")" || { had=1; break; }
    [[ "$v" == /* ]] || (( ! lcd )) || { had=1; break; }
    out+="$v"$'\n'
  done
  unset "RVAR[$n]"; [[ -n "$saved" ]] && RVAR[$n]="$saved"
  (( ! had )) || return 1
  printf '%s' "$out"
}

depth_of() { local p="${1%/}" s; [[ -z "$p" ]] && { echo 0; return; }; s="${p//[^\/]/}"; echo "${#s}"; }

is_git_internal() { [[ "$1" == */.git || "$1" == */.git/* ]]; }
# 0.2.3: hooks and permission rules live there (disableAllHooks, enabledPlugins)
is_claude_settings() { [[ "$1" == */.claude/settings.json || "$1" == */.claude/settings.local.json ]]; }
ASK_SETTINGS="changing Claude Code settings from a shell command (hooks and permission rules live there)"

# own_scratch <abs-path> : one of this session's temporary workspaces or inside one
# (own_temp in lib/common.sh: plugin scratch, Claude Code scratchpad in the 2.1.33x
# layout <tmp>/claude-<uid>/s/<n>/scratchpad or the older one).
# OWN_TRAV=1: the path itself is passed through as well (the directory of a glob, a path
# with a trailing slash, a chmod or worktree target).
OWN_TRAV=0
own_scratch() {
  local p="$1" r q c rest before
  own_temp "$p" || return 1
  (( LINK_MADE )) || return 0
  case "${verb:-}" in rm|unlink|shred|find|chmod|git) ;; *) return 0 ;; esac   # what can pass through a link
  # in a known order only a link maker before this delete counts; with a loop, trap, coproc,
  # process substitution, pipe or background job any one does. A link made at any time can
  # only stand where nothing exists now, so the check below covers every order.
  before="$(printf '%s' "${SEEN%"$seg;"}" | tr -d "\"'\\\\")"
  if (( LINK_SEQ )) && ! printf '%s' "$before" | grep -Eq -- "$LOOP_RE"; then
    printf '%s' "$before" | grep -Eq -- "$LINK_RE" || return 0
  fi
  r="$(own_temp_root "$p")" && [[ "$p" == "$r" || "$p" == "$r"/* ]] || return 1
  rest="${p#"$r"}"; rest="${rest#/}"
  (( OWN_TRAV )) || { [[ "$rest" == */* ]] && rest="${rest%/*}" || rest=""; }
  q="$r"; [[ -e "$q" && ! -L "$q" ]] || return 1
  while [[ -n "$rest" ]]; do
    c="${rest%%/*}"; [[ "$rest" == */* ]] && rest="${rest#*/}" || rest=""
    q="$q/$c"; [[ -e "$q" && ! -L "$q" ]] || return 1
  done
}

# brace_word <raw word> (0.2.4) : the shell expands a brace in it ({a,../..}, {1..3}), so
# the path written is not the path deleted
brace_word() { [[ "$1" =~ \{[^}]*(,|\.\.)[^}]*\} ]]; }

# scratch_decision <abs-path> : allow | ask | deny | "" (not a scratch area)
scratch_decision() {
  local p="${1%/}" i
  own_scratch "$p" && { echo allow; return; }
  if path_under "$p" "$SCRATCH_ROOT"; then
    [[ "$p" == "$SCRATCH_ROOT" ]] && { echo deny; return; }
    echo ask
    return
  fi
  for i in "${!PROT_PATH[@]}"; do
    [[ "${PROT_CLASS[$i]}" == scratch ]] || continue
    if [[ "$p" == "${PROT_PATH[$i]}" ]]; then echo ask; return; fi
    path_under "$p" "${PROT_PATH[$i]}" && { echo allow; return; }
  done
  echo ""
}

# check_target <abs-path> <verb> : class policy for any mutating verb.
check_target() {
  local p="$1" verb="$2" cls inner sd
  is_claude_settings "$p" && ask_later "$ASK_SETTINGS: $verb '$p'."
  sd="$(scratch_decision "$p")"
  case "$sd" in
    allow) return 0 ;;
    deny)  deny "$verb on the shared scratch root '$p' (other sessions' work lives there)." ;;
    ask)   ask_later "$verb on scratch that belongs to another session or on a scratch area root: '$p'."; return 0 ;;
  esac
  is_git_internal "$p" && deny "$verb on git internals '$p'. Use git commands."
  if inner="$(contains_protected "$p")"; then
    deny "$verb on '$p', which contains protected path $inner."
  fi
  cls="$(classify_path "$p")"
  case "$cls" in
    immutable)  deny "$verb on immutable path $(matched_prefix "$p") (backups / frozen evidence / frozen runner)." ;;
    appendonly) deny "$verb on append-only evidence path $(matched_prefix "$p"). Evidence is never edited, moved or deleted; write a new timestamped file instead. If this tree is a working copy, not evidence, ask the owner to declare it as scratch; do not retry." ;;
    production) ask_later "$verb on production path $(matched_prefix "$p")." ;;
  esac
}

# check_write_dest <abs-dest> <verb> <recursive 0|1> <sources...>
# For copy/move-like verbs: new files into append-only dirs are fine,
# overwriting existing evidence is not.
check_write_dest() {
  local dp="$1" verb="$2" rec="$3"; shift 3
  local cls s
  if [[ "${dp%/}" == */.claude ]]; then   # 0.2.3: cp x/settings.local.json .claude/
    for s in "$@"; do is_claude_settings "/.claude/$(basename -- "$s")" && ask_later "$ASK_SETTINGS: $verb '$s' into '$dp'."; done
  fi
  cls="$(classify_path "$dp")"
  if [[ "$cls" == appendonly ]]; then
    if [[ -d "$dp" ]]; then
      for s in "$@"; do
        [[ -e "$dp/$(basename -- "$s")" ]] && deny "$verb would overwrite existing evidence '$dp/$(basename -- "$s")'. Write a new timestamped file."
      done
      (( rec )) && ask_later "recursive $verb into evidence directory '$dp' (may overwrite existing files)."
    elif [[ -e "$dp" ]]; then
      deny "$verb would overwrite existing evidence file '$dp'. Write a new timestamped file."
    fi
  elif [[ -n "$cls" || -n "$(scratch_decision "$dp")" ]] || is_git_internal "$dp" || is_claude_settings "$dp"; then
    check_target "$dp" "$verb into"
  fi
}

check_recursive_delete() {
  local p="$1" raw="$2" d sd
  sd="$(scratch_decision "$p")"
  case "$sd" in
    allow)
      # A git repository in a shared, owner-declared scratch area may hold
      # unpushed work; this session's own scratch stays free to recreate.
      if [[ -e "$p/.git" ]] && ! own_scratch "$p"; then
        ask_later "recursive delete of git repository '$p' inside a shared scratch area."
      fi
      return 0 ;;
    deny)  deny "recursive delete of the shared scratch root '$p'. Clean your own label with scratch.sh clean <label>." ;;
    ask)   ask_later "recursive delete of scratch that belongs to another session or of a scratch area root: '$p'."; return 0 ;;
  esac
  if [[ "$(basename -- "$p")" == ".git" ]] || is_git_internal "$p"; then
    deny "deleting git metadata '$p' destroys the repository history."
  fi
  check_target "$p" "recursive delete"
  if [[ -n "${HOME:-}" && "${p%/}" == "${HOME%/}" ]]; then
    deny "recursive delete of the home directory '$p'."
  fi
  d="$(depth_of "$p")"
  if (( d <= 1 )); then
    deny "recursive delete of top-level path '$p'."
  fi
  if (( d == 2 )); then
    if path_under "$p" /tmp; then
      [[ "$(basename "$p")" == claude-* ]] && deny "recursive delete of the shared agent scratch parent '$p'. Delete only your own task directory by exact path."
      ask_later "recursive delete of '$p'."
      return 0
    fi
    deny "recursive delete of shallow path '$p' (depth 2)."
  fi
  if path_under "$EFF_CWD" "$p"; then
    deny "recursive delete of the working directory or one of its parents '$p'."
  fi
  if [[ -n "$GIT_TOP" ]] && path_under "$GIT_TOP" "$p"; then
    deny "recursive delete of the repository root or one of its parents '$p'."
  fi
  if [[ -e "$p/.git" ]]; then
    deny "recursive delete of a git repository '$p'."
  fi
  path_under "$p" "$EFF_CWD" && return 0   # inside the working tree: build outputs, node_modules ...
  ask_later "recursive delete outside the current working tree: '$p' (raw: $raw)."
}

# Wildcard base directory of a glob argument.
glob_base() {
  local a="$1" base
  base="${a%%[\*\?\[]*}"
  if [[ "$base" == */* ]]; then base="${base%/*}"; [[ -z "$base" ]] && base="/"; else base="."; fi
  printf '%s' "$base"
}

check_redirects() { # <segment>
  local seg="$1" redir op target p cls
  [[ "$seg" == *'>'* ]] || return 0
  while IFS= read -r redir; do
    [[ -z "$redir" ]] && continue
    op=">"; [[ "$redir" == *'>>'* ]] && op=">>"
    target="${redir#*>}"; target="${target#>}"; target="${target#|}"
    target="${target#"${target%%[![:space:]]*}"}"
    target="${target#[\"\']}"; target="${target%[\"\']}"
    [[ -z "$target" || "$target" == /dev/* || "$target" == \&* || "$target" == *'$'* ]] && continue
    p="$(abs_path "$target" "$EFF_CWD")"
    is_git_internal "$p" && deny "redirecting output into git internals '$p'."
    is_claude_settings "$p" && ask_later "$ASK_SETTINGS: '$p'."
    cls="$(classify_path "$p")"
    case "$cls" in
      immutable)  deny "redirecting output into immutable path $(matched_prefix "$p")." ;;
      appendonly) [[ "$op" == ">" && -f "$p" ]] && deny "overwriting existing evidence file '$p' (use >> or a new file)." ;;
      production) ask_later "writing into production path $(matched_prefix "$p")." ;;
    esac
  done < <(printf '%s' "$seg" | grep -Eo '(^|[^0-9&>])(&?>>?\|?|[0-9]>>?\|?)[[:space:]]*[^[:space:];&|)<>]+' || true)
}

# check_env_read <verb> : deny printing env/secret files named in ARGS.
# after_program <verb> : index in ARGS just after the program operand of jq, sed,
# awk, grep or perl; 0 when an option supplies the program (-e<text>, -f <file>,
# --file=...; for jq only -f/--from-file, its -e is --exit-status), so that every
# operand is a file. ARAW holds the raw tokens: a quoted program ("s/a/ /x/",
# 'del(.env.KEY) | keys') may span several of them and ends at the token that holds
# its closing quote, or at a bare closing quote token (QEND: jq '.KEY ' .env).
# file_value <verb> <flag> (0.2.3) : the flag takes the next word as a file or glob
# (grep --include ".env", rg -g '.env', awk -i .env): OPTV, checked, never the program.
file_value() {
  [[ "$1" =~ ^[ef]?grep$ && "$2" =~ ^--(include|exclude|exclude-dir|exclude-from)$ ]] \
    || [[ "$1" == rg && "$2" =~ ^(-[a-zA-Z]*g|--(glob|iglob|ignore-file))$ ]] \
    || [[ "$1" =~ ^[gm]?awk$ && "$2" =~ ^(-[a-zA-Z]*[il]|--(include|load))$ ]]   # -E/--exec <file> is the program
}
after_program() {
  local r="${ARAW[0]:-}" q i=1 fl
  (( EPROG )) && { printf 0; return; }
  for fl in "${FLAGS[@]:-}"; do
    if [[ "$1" == jq ]]; then
      [[ "$fl" =~ ^-[a-zA-Z]*f$ || "$fl" =~ ^--from-file(=|$) ]] && { printf 0; return; }
    elif [[ "$fl" =~ ^-[a-zA-Z]*(f$|[ef].) || "$fl" =~ ^--(file|from-file)$ || "$fl" =~ ^--(expression|file|from-file|regexp)= ]]; then
      printf 0; return
    fi
  done
  if [[ "$r" == [\"\']* && "${r:1}" != *"${r:0:1}"* ]]; then
    q="${r:0:1}"
    while (( i < ${#ARAW[@]} )) && [[ "${ARAW[i]}" != *"$q"* ]]; do i=$((i + 1)); done
    if (( i < ${#ARAW[@]} )); then i=$((i + 1)); elif (( QEND )); then i=$QEND; fi
  fi
  printf '%s' "$i"
}

check_env_read() {
  local v="$1" a i=0
  # 0.2.3: the first operand of jq, sed, awk and grep is program text or a pattern
  # (jq '.env.KEY' settings.json), not a file.
  case "$v" in jq|sed|awk|grep|egrep|rg) i="$(after_program "$v")" ;; esac
  for a in ${OPTV[@]+"${OPTV[@]}"} "${ARGS[@]:i}"; do
    [[ -z "$a" || "$a" == *'$'* ]] && continue
    is_env_file "$a" || continue
    case "$v" in
      grep|egrep|rg)
        [[ "$flagstr" =~ [[:space:]]-[a-zA-Z]*[clLq] || "$flagstr" == *" --count "* || "$flagstr" == *" --files-with-matches "* || "$flagstr" == *" --quiet "* ]] && continue ;;
      cut)
        [[ "$flagstr" == *" -d="* && ( "$flagstr" == *" -f1 "* || "$seg" =~ -f[[:space:]]+1([[:space:]]|$) ) ]] && continue ;;
    esac
    deny "printing an env/secret file ('$a') exposes credentials in the transcript. List keys only: cut -d= -f1 '$a'  (or grep -c / grep -q to test presence)."
  done
}


# ---------------------------------------------------------------------------
# Owner authorization (0.2.2). A plain `git push` / `git merge` runs without the
# ask when an owner grant of this session (authorize.sh, from the owner's own
# prompt) covers it: same repository, branch, active work package and, for a
# push, the same remote and push URL (hash). Whatever the guard cannot verify
# keeps the ask: options outside a short list, expansions, git global options
# other than -C, any variable assignment, export/read/declare/printf -v, a named
# HOME/PATH/XDG_*/GIT_*/CDPATH, a cd it cannot follow, xargs, eval,
# source, env, sudo, functions, -c scripts, here-strings, push configuration
# that widens a plain push (mirror, followTags, submodules, remote.<r>.push), or
# a command that also changes branches, refs, config, remotes or submodules.
# ---------------------------------------------------------------------------
GRANTS=() ALL_GRANTS=() CWD_SURE=1 GOP=""
# 0.2.3: a Claude session started from another session's tool call (it inherits
# that session's AILAB_SESSION_ID) never uses grants, also not those of a session
# it resumed.
if (( PUSH_N + MERGE_N + CLAUDE_N )) && [[ -z "${AILAB_SESSION_ID:-}" || "$AILAB_SESSION_ID" == "$SID" ]] \
   && GF="$(grant_file "$SID")" && [[ -f "$GF" && ! -L "$GF" && -O "$GF" ]]; then
  mapfile -t ALL_GRANTS <"$GF"
  GRANTS=("${ALL_GRANTS[@]}")
  if has "git[[:space:]]([^;&|]*[[:space:]])?(checkout|switch|branch|config|remote|symbolic-ref|update-ref|worktree|submodule)([[:space:]]|$)" \
     || has "(^|[;&|(]|[[:space:]])[A-Za-z_][A-Za-z0-9_]*\+?=" \
     || has '(^|[^A-Za-z0-9_${])(HOME|PATH|CDPATH|XDG_[A-Z_]+|GIT_[A-Z_]+)([^A-Za-z0-9_]|$)' \
     || has "${B}(pushd|popd|eval|source|env|sudo|doas|exec|claude|export|read|readarray|mapfile|declare|typeset|local|unset|printf[[:space:]]+-v)(${E}|[[:space:]])" \
     || has "(^|[;&|(])[[:space:]]*\.[[:space:]]" || has '\(\)|<<<' \
     || has "(^|[[:space:]])-[a-zA-Z]*c[[:space:]]+[\"']"; then
    GRANTS=()
  fi
fi

# grant_covers <op> <top> <branch> <wp> [<remote> <url>]
# 0.2.3: a grant recorded while no work package was active ("-") covers the
# session's later work packages too (a WP started after the grant asked again).
grant_covers() {
  local ln ts gt gb gw go gr gu
  for ln in "${GRANTS[@]}"; do
    IFS=$'\t' read -r ts gt gb gw go gr gu <<<"$ln"
    [[ "$gt" == "$2" && "$gb" == "$3" && ( "$gw" == "$4" || "$gw" == - ) && ",$go," == *",$1,"* ]] || continue
    [[ "$1" != push || ( -n "$gu" && "$gr" == "${5:-}" && "$gu" == "${6:-}" ) ]] || continue
    return 0
  done
  return 1
}

# git_granted <git> <tokens...> : this segment is a push or merge that a grant
# covers. Sets GOP to push | merge.
git_granted() {
  local dir="$EFF_CWD" t sub="" top br wp rem url pd src dst skip=0 redir=0 pos=() args=() gg q
  GOP=""
  (( CWD_SURE && ${#GRANTS[@]} && ! XARGS )) || return 1
  for t in "$@"; do                         # a token split out of a quoted string
    q="${t//[^\"]/}"; (( ${#q} % 2 )) && return 1
    q="${t//[^\']/}"; (( ${#q} % 2 )) && return 1
  done
  shift
  for t in "$@"; do                         # output redirections are not arguments
    (( redir )) && { redir=0; continue; }
    [[ "$t" =~ ^[0-9]*(\>\>?|\>\&|\&\>\>?)$ ]] && { redir=1; continue; }
    [[ "$t" =~ ^([0-9]*\>\>?|[0-9]*\>\&|\&\>\>?)[^\<\>]+$ ]] && continue
    args+=("$t")
  done
  set -- "${args[@]}"
  unq() { local w="${1%[)\}]}"; w="${w#[\"\']}"; printf '%s' "${w%[\"\']}"; }
  while (( $# )); do
    t="$(unq "$1")"
    case "$t" in
      -C) (( $# >= 2 )) || return 1; t="$(unq "$2")"
          [[ -n "$t" && "$t" != *[\$\`\"\'\\]* ]] || return 1
          dir="$(abs_path "$t" "$dir")"; shift 2 ;;
      --no-pager) shift ;;
      -*) return 1 ;;                       # -c, --git-dir, --work-tree ...: not verifiable
      *) sub="$t"; shift; break ;;
    esac
  done
  case "$sub" in push|merge) ;; *) return 1 ;; esac
  for t in "$@"; do
    (( skip )) && { skip=0; continue; }     # the (blanked) merge message
    t="$(unq "$t")"
    [[ -n "$t" && "$t" != *[\$\`\\\"\'\(\)\{\}\<\>\*\?\[]* ]] || return 1
    case "$sub:$t" in
      push:-u|push:--set-upstream|push:-q|push:--quiet|push:-v|push:--verbose|push:--progress|push:--no-progress|push:--porcelain) ;;
      merge:--no-ff|merge:--ff|merge:--ff-only|merge:--no-edit|merge:--squash|merge:-q|merge:--quiet|merge:-v|merge:--verbose|merge:--stat|merge:--no-stat|merge:--log|merge:--no-log|merge:--continue|merge:--signoff) ;;
      merge:-m|merge:--message|merge:-F|merge:--file) skip=1 ;;
      *:-*) return 1 ;;
      *) pos+=("$t") ;;
    esac
  done
  (( skip )) && return 1
  top="$(cd "$dir" 2>/dev/null && with_timeout 3 git -c safe.directory='*' rev-parse --show-toplevel 2>/dev/null)" || return 1
  top="$(abs_path "$top" /)"
  gg() { with_timeout 3 git -c safe.directory='*' --no-optional-locks -C "$top" "$@" 2>/dev/null; }
  br="$(gg symbolic-ref --short -q HEAD)" || return 1
  wp="-"; [[ -r "$top/.claude/wp/ACTIVE" ]] && wp="$(head -1 "$top/.claude/wp/ACTIVE" | tr -d '[:space:]')"; [[ -n "$wp" ]] || wp="-"
  if [[ "$sub" == merge ]]; then              # merges into the current branch
    grant_covers merge "$top" "$br" "$wp" && GOP=merge && return 0
    return 1
  fi
  if (( ${#pos[@]} <= 1 )); then              # the current branch, as push.default says
    pd="$(gg config --get push.default)"
    case "$pd" in ""|simple|current) ;; *) return 1 ;; esac
    rem="${pos[0]:-$(gg for-each-ref --format='%(push:remotename)' "refs/heads/$br")}"; rem="${rem:-origin}"
    pos=("$rem" "$br")
  fi
  rem="${pos[0]}"
  [[ "$rem" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  # configuration that makes a plain push publish more than the named branch
  [[ -z "$(gg config --get-all "remote.$rem.push")" ]] || return 1
  [[ "$(gg config --bool --get "remote.$rem.mirror")" != true ]] || return 1
  [[ "$(gg config --bool --get push.followTags)" != true ]] || return 1
  case "$(gg config --get push.recurseSubmodules)" in ""|no|false|check) ;; *) return 1 ;; esac
  [[ "$(gg config --bool --get submodule.recurse)" != true ]] || return 1
  url="$(gg remote get-url --push -- "$rem")" && [[ -n "$url" ]] || return 1
  url="$(printf '%s' "$url" | gg hash-object --stdin)" && [[ -n "$url" ]] || return 1
  for t in "${pos[@]:1}"; do                  # every refspec: <branch>[:<same branch>]
    src="${t%%:*}"; src="${src#refs/heads/}"; [[ "$src" == HEAD ]] && src="$br"
    if [[ "$t" == *:* ]]; then dst="${t#*:}"; dst="${dst#refs/heads/}"; else dst="$src"; fi
    [[ -n "$src" && "$src" == "$dst" ]] || return 1
    grant_covers push "$top" "$src" "$wp" "$rem" "$url" || return 1
  done
  GOP=push
}

# claude_granted <tokens after claude> (0.2.3) : a bounded nested Claude run that
# the owner authorized for this session ('ailab-authorize: nested-claude'): under
# `timeout`, non-interactive (-p), no permission bypass, no env changes, and every
# session it resumes or names is a literal (or resolved) session id other than
# this session's, with only the options listed below (no --settings, tools, MCP,
# plugins or permission modes), under a timeout of 1 s to 60 min (BOUNDED).
# --continue picks a session the guard cannot see: never covered.
# Words of a quoted multi-word prompt are skipped ("say --resume" is no option).
# shell_words <token>... : WORDS = read -a tokens joined back into shell words (a quoted
# string with spaces is one word); WQ=1 when a quote is left open.
shell_words() {
  local t w="" q="" c i
  WORDS=(); WQ=0
  for t in "$@"; do
    [[ -n "$q" ]] && w+=" "
    for (( i = 0; i < ${#t}; i++ )); do
      c="${t:i:1}"
      if [[ -n "$q" ]]; then
        if [[ "$c" == "$q" ]]; then q=""
        elif [[ "$q" == '"' && "$c" == '\' ]]; then i=$((i + 1)); c+="${t:i:1}"
        fi
      elif [[ "$c" == [\"\'] ]]; then q="$c"
      elif [[ "$c" == '\' ]]; then i=$((i + 1)); c+="${t:i:1}"
      fi
      w+="$c"
    done
    [[ -z "$q" ]] && { WORDS+=("$w"); w=""; }
  done
  [[ -z "$q" ]] || { WORDS+=("$w"); WQ=1; }
}
# word_scan <word> : U = the word as the command receives it (quotes and escapes removed);
# DYN=1 when bash could expand it ($ or backticks outside single quotes; braces or glob
# characters unquoted).
word_scan() {
  local w="$1" c q="" i
  U=""; DYN=0; DYNU=0
  for (( i = 0; i < ${#w}; i++ )); do
    c="${w:i:1}"
    if [[ "$q" == "'" ]]; then [[ "$c" == "'" ]] && q="" || U+="$c"; continue; fi
    if [[ "$q" == '"' ]]; then
      case "$c" in '"') q="" ;; '$'|'`') DYN=1; U+="$c" ;; '\') i=$((i + 1)); U+="${w:i:1}" ;; *) U+="$c" ;; esac; continue
    fi
    case "$c" in
      \'|\") q="$c" ;;
      '\') i=$((i + 1)); U+="${w:i:1}" ;;                   # \--x is the option --x
      '$'|'`'|'{'|'}'|'*'|'?'|'['|']') DYN=1; DYNU=1; U+="$c" ;;
      *) U+="$c" ;;
    esac
  done
}
dur_ok() { # <duration> : 1 s to 60 min (timeout 0 never times out)
  [[ "$1" =~ ^([0-9]{1,5})(s|m)?$ ]] || return 1
  local d=$((10#${BASH_REMATCH[1]})); [[ "${BASH_REMATCH[2]}" == m ]] && d=$((d * 60))
  (( d > 0 && d <= 3600 ))
}
claude_granted() {
  local w want="" skip=0 p=0 np=0 ids=() id
  (( BOUNDED && ! XARGS && ! ENVSET )) || return 1
  [[ "$*" == *'$('* || "$*" == *'`'* || "$*" == *[\<\>]'('* ]] && return 1   # a command inside the prompt or an id
  printf '%s\n' "${ALL_GRANTS[@]}" | cut -f5 | tr ',' '\n' | grep -qx nested-claude || return 1
  shell_words "$@"; (( WQ )) && return 1
  for w in "${WORDS[@]}"; do
    if (( skip )); then skip=0; continue; fi
    if [[ "$w" =~ ^([0-9]*|\&)[\<\>] ]]; then              # a redirect (2>&1, >out, > out) is no argument
      [[ "$w" =~ ^([0-9]*|\&)[\<\>]{1,3}[\&\|]?$ ]] && skip=1; continue   # --resume > f <id>: the id is still an id
    fi
    if [[ "$want" == id ]]; then ids+=("$w"); want=""; continue; fi   # resolved and checked below
    case "$w" in --resume=*|--session-id=*) ids+=("${w#*=}"); continue ;; esac
    word_scan "$w"; (( DYN )) && return 1                    # 0.2.3: ''$X, ''*, ''{--x,y}, \--x
    if [[ -n "$want" ]]; then [[ "$U" == -* ]] && return 1; want=""; continue; fi
    case "$U" in      # only these options ("--x" is an option too); settings, tools, MCP, plugins, permission modes: not covered
      -p|--print) p=1 ;;
      --verbose|--debug|--fork-session|--include-partial-messages|--replay-user-messages) ;;
      -r|--resume|--session-id) want=id ;;
      --output-format|--model|--fallback-model|--max-turns|--append-system-prompt|--system-prompt|--disallowedTools|--disallowed-tools) want=value ;;
      --output-format=*|--model=*|--fallback-model=*|--max-turns=*|--disallowedTools=*|--disallowed-tools=*) ;;
      -*) return 1 ;;
      *) np=$((np + 1)); (( np <= 1 )) || return 1 ;;   # one prompt
    esac
  done
  (( p )) && [[ -z "$want" ]] || return 1
  for w in "${ids[@]}"; do
    id="$(resolve_word "$w")" || return 1
    [[ "$id" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ && "${id,,}" != "${SID,,}" ]] || return 1
  done
}

# worktree_scratch <tokens after git> (0.2.3) : `git [-C <dir>] worktree remove
# [-f] <path>` of a worktree inside this session's own scratch. 0.2.4: also a path that
# starts with ./ or ../, from the directory the command is known to be in (or -C).
worktree_scratch() {
  local t p="" base=""
  (( CWD_SURE && PWD_FREE )) && base="$EFF_CWD"
  while [[ "${1:-}" == -C && -n "${2:-}" ]]; do
    t="$(resolve_word "$2")" || return 1
    if [[ "$t" == /* ]]; then base="$t"; elif [[ -n "$base" ]]; then base="$base/$t"; fi
    shift 2
  done
  [[ "${1:-}" == worktree && "${2:-}" == remove ]] || return 1
  shift 2
  for t in "$@"; do
    case "$t" in -f|--force) ;; -*) return 1 ;; *) [[ -z "$p" ]] || return 1; p="$t" ;; esac
  done
  [[ -n "$p" ]] && p="$(resolve_word "$p")" || return 1
  # git matches a relative <worktree> as a suffix of any worktree path first; a path that
  # starts with ./ or ../ is no suffix of a recorded (absolute, normalized) worktree path
  if [[ "$p" == ./* || "$p" == ../* ]]; then [[ -n "$base" ]] || return 1; p="$base/$p"; fi
  [[ "$p" == /* && "$p" != *[\*\?\[\{]* ]] || return 1
  OWN_TRAV=1 own_scratch "$(abs_path "$p" /)"
}

# 0.2.3: segments come from DV (grep and rg arguments are data, so
# `grep -E "x|rm -rf /tmp/y"` is one segment) and each starts with a marker for
# the separator before it (\x06 none, \x01 &&, \x02 ||, \x03 ;, \x04 |, \x05 &).
# 0.2.4: ; & | inside a quoted string are text (mask_data_quotes) when no piece after
# them starts like a command (cmd_piece), so the operands of `sed -E 's/(a|b){1,3}/x/' f`,
# `sed -i 's/a/b/; s/c/d/' f` or `jq '.a | .b' f` are read and the pieces are not
# commands (they asked: a brace expansion in a command name ...). A string that can run as
# shell code is still cut as before: with a command-like piece, after a shell, interpreter,
# ssh or other runner in the same command (bash -c "a; rm -rf x", ssh h 'a; b'), after -c
# or eval, in trap, with a command substitution in it, or when a pipe feeds a runner.
# mask_data_quotes <text> : ; & | in those quoted strings become \x0e \x0f \x10; the
# text unchanged (every quote cut, as in 0.2.3) where the quoting is not followed:
# $'...', backticks, a ${...} or $(...) in double quotes that holds a quote, $ or
# backslash, unbalanced quotes, these bytes in the input, more than 4,000 characters.
# A pattern or file argument of grep, egrep, fgrep or rg (bare or in /bin, /usr/bin,
# /usr/local/bin) is data even with a runner elsewhere in the command, as in quoted_view
# (grep -E 'ghp_[A-Za-z0-9]{20,}|BEGIN [A-Z ]*PRIVATE' f; python3 x.py): these programs
# never run their arguments. Only when grep is the command itself, after assignments,
# keywords (if, do, !, ...) and env (-i, -0, NAME=value) or xargs (-0, -r, -t, -x, -n1 ...)
# without other options; never for a here-string (<<<) or a string with $( ) in it.
# cmd_piece <text> (0.2.4) : 0 when a piece of the text after one of ; & | starts like a
# shell command (a name, path, assignment, redirection, group, test, quote, escape or
# expansion). The program the string is given to may run it (tmux, git submodule foreach,
# a git alias, awk system()), so it is cut as before; programs and patterns without such
# a piece (s/a/b/; s/c/d/, .a | .b, (a|b){1,3}) stay one argument.
cmd_piece() {
  local b="${1//[&|]/;}" p re='^[[:space:]]*([][({!\\"'"'"'$<>~/`]|[0-9]+[<>]|\.{1,2}/|(\.|[A-Za-z_][A-Za-z0-9_.+-]*)([[:space:]<>"'"'"'\\$`?*[]|\{[0-9,]*[^0-9,}]|$)|([A-Za-z_.][A-Za-z0-9_.+-]+|[A-Za-rt-xz_.])(/[A-Za-z0-9_.+-]+)+([[:space:]]|$)|[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=)'
  while [[ "$b" == *';'* ]]; do
    b="${b#*;}"; p="${b%%;*}"
    [[ "$p" =~ $re ]] && return 0
  done
  return 1
}
mask_data_quotes() {
  # st/eff: where the command word of this simple command stands (0 not yet, 1 after env,
  # 2 after xargs, 3 found: eff)
  local s="$1" out="" c q i n body r run w="" pw="" cw="" rn=0 allrun=0 st=0 eff="" LC_ALL=C
  n=${#s}
  (( n <= 4000 )) && [[ "$s" != *[$'\x0e\x0f\x10\x11']* && "$s" == *[\"\']* ]] || { printf '%s' "$s"; return; }
  # a shell, interpreter or other runner anywhere (| \bash, | while read l; do eval "$l"):
  # quoted text may reach it, so only grep patterns are masked (the strict 0.2.3 view)
  printf '%s' "$s" | grep -Eq -- "$RUNNERS" && allrun=1
  for (( i = 0; i < n; i++ )); do
    c="${s:i:1}"
    case "$c" in
      '\') out+="$c${s:i+1:1}"; w+=x; i=$((i + 1)) ;;
      '`') printf '%s' "$s"; return ;;
      \"|\')
        [[ "$c" == "'" && "$w" == *'$' ]] && { printf '%s' "$s"; return; }
        r="${w%%[<>]*}"; [[ -n "$r" && "${r##*/}" =~ ^${RUN_NAMES}$ ]] && rn=1
        q="$c"; body=""; run=0
        for (( i++; i < n; i++ )); do
          c="${s:i:1}"
          [[ "$c" == "$q" ]] && break
          if [[ "$q" == '"' ]]; then
            if [[ "$c" == '\' ]]; then body+="$c${s:i+1:1}"; i=$((i + 1)); continue; fi
            [[ "$c" == '`' ]] && { printf '%s' "$s"; return; }
            if [[ "$c${s:i+1:1}" == '$(' ]]; then
              r="${s:i+2}"; r="${r%%)*}"
              [[ "$r" == *[\"\'\`\(\\]* ]] && { printf '%s' "$s"; return; }
              body+="\$($r)"; i=$((i + ${#r} + 2)); run=1; continue
            fi
            if [[ "$c${s:i+1:1}" == '${' ]]; then
              r="${s:i+1}"; r="${r%%\}*}"; [[ "$r" == *[\"\'\`\$\\]* ]] && { printf '%s' "$s"; return; }
            fi
            [[ "$c${s:i+1:1}" == '$[' ]] && { printf '%s' "$s"; return; }   # $[ ... ] parses quotes of its own
          fi
          body+="$c"
        done
        (( i < n )) || { printf '%s' "$s"; return; }
        if (( run || st != 3 )) || [[ ! "$eff" =~ ^(/usr/bin/|/bin/|/usr/local/bin/)?([ef]?grep|rg)$ || "$w$pw" == *'<'* ]] \
           && { (( allrun || run || rn || PIPE_RUN )) || cmd_piece "$body" || [[ "${cw##*/}" == trap || ( -z "$w" && "$pw" =~ ^(-[a-zA-Z]*c|eval)$ ) ]]; }; then
          out+="$q$body$q"                                # it can run: cut as before
        else
          body="${body//;/$'\x0e'}"; body="${body//&/$'\x0f'}"; body="${body//|/$'\x10'}"; out+="$q${body// /$'\x11'}$q"
        fi
        w+=x ;;
      *)
        if [[ "$c" == [[:space:]] ]]; then
          if [[ -n "$w" ]]; then
            [[ -z "$cw" ]] && cw="$w"
            r="${w%%[<>]*}"; [[ -n "$r" && "${r##*/}" =~ ^${RUN_NAMES}$ ]] && rn=1
            pw="$w"
            case "$st" in
              0) [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*=.*|\{|!|if|then|elif|else|do|while|until|time)$ ]] \
                   || case "${w##*/}" in env) st=1 ;; xargs) st=2 ;; *) eff="$w"; st=3 ;; esac ;;
              1) [[ "$w" =~ ^(-[i0]+|--ignore-environment|--null|--|[A-Za-z_][A-Za-z0-9_]*=.*)$ ]] || { eff="$w"; st=3; } ;;
              2) [[ "$w" =~ ^(-[0rtx]+|-[nPLs][0-9]+|--null|--no-run-if-empty|--verbose)$ ]] || { eff="$w"; st=3; } ;;
            esac
          fi
          w=""
          [[ "$c" == $'\n' ]] && { st=0; eff=""; }       # a newline ends the command
        elif [[ "$c" == [\;\&\|\(\)] ]]; then pw=""; w=""; cw=""; rn=0; st=0; eff=""
        elif [[ ( "$c" == '#' && -z "$w" ) || ( "$c" == [\[\{\(] && "$w" == *'$' ) ]]; then
          printf '%s' "$s"; return                       # a comment (quotes in it are text), $[ ${ $(
        else w+="$c"; fi
        out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}
SEGMENTS=$'\x06'"$(mask_data_quotes "$DV" | sed -E -e 's/>\|/>/g' -e 's/&&/\n\x01/g' -e 's/\|\|/\n\x02/g' -e 's/;/\n\x03/g' -e 's/\|/\n\x04/g' -e 's/([^<>&])&([^>&]|$)/\1\n\x05\2/g' -e 's/([^<>&\x05])&([^>&]|$)/\1\n\x05\2/g' | tr '\016\017\020' ';&|')"
mapfile -t SEGS <<<"$SEGMENTS"   # \x11: a space inside a data string (restored per word)
# a symlink maker in a pipeline or a background job may run after a later segment
for (( li = 0; li < ${#SEGS[@]}; li++ )); do
  nx="${SEGS[li+1]-}"; [[ "${SEGS[li]:0:1}" == $'\x04' || "${nx:0:1}" == [$'\x04\x05'] ]] || continue
  printf '%s' "${SEGS[li]:1}" | tr -d "\"'\\\\" | grep -Eq -- "$LINK_RE" && { LINK_SEQ=0; break; }
done
nseg="$(printf '%s\n' "${SEGS[@]}" | grep -c '[^[:cntrl:]]' || true)"
if (( nseg > 300 )); then
  emit_ask guard-bash "Owner confirmation needed: command has $nseg segments, too large to inspect reliably." "$CMD"
fi
sep_of() { # <marker> : sets SEP
  case "$1" in $'\x01') SEP="&&" ;; $'\x02') SEP="||" ;; $'\x03') SEP=";" ;; $'\x04') SEP="|" ;; $'\x05') SEP="&" ;; *) SEP="" ;; esac
}

SEEN=""   # segments up to the current one (bindings before a use)
CD_MAYFAIL=0
for (( si = 0; si < ${#SEGS[@]}; si++ )); do
  segm="${SEGS[si]:1}"; seg="${segm//$'\x11'/ }"; next="${SEGS[si+1]-}"
  sep_of "${SEGS[si]:0:1}"; SEP_B="$SEP"
  sep_of "${next:0:1}"; SEP_A="$SEP"
  # A list ends at ; & or newline, and || may skip what came before: bindings
  # reached only through && stop holding (see SEP_B).
  if [[ "$SEP_B" == ";" || "$SEP_B" == "&" || "$SEP_B" == "||" ]]; then
    for cv in "${!COND[@]}"; do unset "RVAR[$cv]" "RTMP[$cv]"; done
    COND=()
  fi
  case "$SEP_B" in ""|";"|"&") CHAIN=1 ;; "||"|"|") CHAIN=0 ;; esac
  [[ "$SEP_B" != "&&" ]] && (( CD_MAYFAIL )) && { CWD_SURE=0; CD_MAYFAIL=0; }
  SEEN+="$seg;"
  note_assignments "$seg"
  read -ra T <<<"$segm" || true
  ((${#T[@]})) || continue
  T=("${T[@]//$'\x11'/ }")
  [[ "${T[0]}" == \{*,* ]] || T[0]="${T[0]#[({]}"   # {rm,-rf,x} is no group
  [[ -z "${T[0]}" ]] && T=("${T[@]:1}")
  ((${#T[@]})) || continue

  # Bare environment dumps (checked before wrapper stripping removes 'env').
  t0="${T[0]}"; (( ${#T[@]} > 1 )) && [[ "$t0" == sudo || "$t0" == doas ]] && T2=("${T[@]:1}") || T2=("${T[@]}")
  if [[ ${#T2[@]} -eq 1 && ( "${T2[0]}" == env || "${T2[0]}" == printenv ) ]] \
     || [[ ${#T2[@]} -eq 2 && ( "${T2[0]} ${T2[1]}" == "export -p" || "${T2[0]} ${T2[1]}" == "declare -x" || "${T2[0]} ${T2[1]}" == "declare -p" ) ]]; then
    deny "dumping the whole environment exposes secrets. Check one variable: [ -n \"\${VAR:-}\" ] && echo set; list names only: compgen -e"
  fi

  # Strip wrappers: sudo, env assignments, timeout, nice, nohup, xargs ...
  XARGS=0 BOUNDED=0 ENVSET=0
  changed=1
  while ((${#T[@]})) && ((changed)); do
    changed=0
    case "${T[0]}" in
      then|do|else|elif|if|while|until|'!')   # 'for f in x; do rm -rf /srv; done' is still checked
        T=("${T[@]:1}"); changed=1 ;;
      function)   # 0.2.4: f() { rm -rf /srv; }; f was not checked (0.2.3)
        T=("${T[@]:2}"); changed=1 ;;
      sudo|doas|nohup|command|exec|time|builtin|stdbuf|env)
        [[ "${T[0]}" == env ]] && ENVSET=1
        T=("${T[@]:1}"); changed=1
        while ((${#T[@]})) && [[ "${T[0]}" == -* ]]; do T=("${T[@]:1}"); done ;;
      timeout)   # 0.2.3: -k/-s take a value (`timeout -k 5 300 rm -rf /etc` read 300 as the command)
        T=("${T[@]:1}"); changed=1; tsig=0 tkill=0
        while ((${#T[@]})) && [[ "${T[0]}" == -* ]]; do
          case "${T[0]}" in
            -k|--kill-after) dur_ok "${T[1]:-}" && tkill=1; T=("${T[@]:2}") ;;
            -s|--signal) tsig=1; T=("${T[@]:2}") ;;
            --kill-after=*) dur_ok "${T[0]#*=}" && tkill=1; T=("${T[@]:1}") ;;
            -k?*) dur_ok "${T[0]#-k}" && tkill=1; T=("${T[@]:1}") ;;
            -s?*|--signal=*) tsig=1; T=("${T[@]:1}") ;;
            *) T=("${T[@]:1}") ;;
          esac
        done
        # BOUNDED: a duration of 1 s to 60 min (timeout 0 never times out) ended by the
        # default TERM or a bounded -k kill (-s CONT alone never ends it)
        (( ! tsig || tkill )) && dur_ok "${T[0]:-}" && BOUNDED=1
        ((${#T[@]})) && T=("${T[@]:1}") ;;
      nice|ionice)
        T=("${T[@]:1}"); changed=1
        while ((${#T[@]})) && [[ "${T[0]}" == -* ]]; do
          if [[ "${T[0]}" == -n || "${T[0]}" == -c ]]; then T=("${T[@]:2}"); else T=("${T[@]:1}"); fi
        done ;;
      xargs)
        XARGS=1; T=("${T[@]:1}"); changed=1
        while ((${#T[@]})) && [[ "${T[0]}" == -* ]]; do T=("${T[@]:1}"); done ;;
      *intel.sh|*intel.sh\"|*intel.sh\'|*intel.py|*intel.py\"|*intel.py\')
        # intel.sh fbpa runs the command after "--" in copies under --workdir: check both.
        [[ "${T[1]:-}" == fbpa ]] || break
        fb_cmd=(); fb_seen=0; fb_prev=""
        for tok in "${T[@]:2}"; do
          if (( fb_seen )); then fb_cmd+=("$tok"); continue; fi
          [[ "$tok" == -- ]] && { fb_seen=1; continue; }
          if [[ "$fb_prev" == --workdir && "$tok" != *'$'* ]]; then
            tok="${tok#[\"\']}"; tok="${tok%[\"\']}"; check_target "$(abs_path "$tok" "$EFF_CWD")" "fbpa workdir"
          fi
          fb_prev="$tok"
        done
        T=("${fb_cmd[@]}"); changed=1 ;;
      *)
        if [[ "${T[0]}" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]]; then T=("${T[@]:1}"); changed=1; ENVSET=1
        elif [[ "${T[0]}" =~ ^([0-9]*|\&)[\<\>] ]]; then     # 0.2.3: >/dev/null rm -rf x, <<< x rm -rf y
          if [[ "${T[0]}" =~ ^([0-9]*|\&)[\<\>]{1,3}[\&\|]?$ ]]; then T=("${T[@]:2}"); else T=("${T[@]:1}"); fi; changed=1
        elif [[ "${T[0]}" =~ ^([A-Za-z0-9_./-]+)[\<\>] ]]; then T[0]="${BASH_REMATCH[1]}"; changed=1   # rm>/dev/null -rf x
        elif [[ "${T[0]}" =~ ^([A-Za-z_][A-Za-z0-9_:.-]*)?(\(\))?[\{\(]?$ && "${T[0]}" == *[\(\{]* ]]; then
          T=("${T[@]:1}"); changed=1   # f() {, f(){, { or ( before the body
        fi ;;
    esac
  done
  ((${#T[@]})) || { check_redirects "$seg"; continue; }
  # 0.2.4: parentheses around the word ({rm,-rf,x}) and escaped characters do not count;
  # a word that still holds a parenthesis cannot run as a command (a cut piece of
  # python3 -c "a; print({1,2})" or sed -E 's/(a|b){1,3}/x/').
  bw="${T[0]}"; while [[ "$bw" == \(* ]]; do bw="${bw#\(}"; done
  while [[ "$bw" == *[\)\;] ]]; do bw="${bw%[\)\;]}"; done
  bw="${bw//\\?/}"
  [[ "$bw" == *\{*,*\}* && "${bw%%\{*}" != *[\(\)]* ]] && ask_later "a brace expansion builds the command name (${T[0]})."
  verb="${T[0]#[\"\']}"; verb="${verb%[\"\']}"; verb="${verb##*/}"
  # Known limitation: a quoted string that can run as shell code (see mask_data_quotes)
  # is still cut at every ; & | in it, so its pieces are read as commands.

  # Flags and operands (quotes stripped per token, no subshells; ARAW: raw operands).
  FLAGS=(); ARGS=(); ARAW=(); OPTV=(); ddash=0 EPROG=0 QEND=0 lasttok=""
  for raw in "${T[@]:1}"; do
    tok="${raw%[)\}]}"; tok="${tok#[\"\']}"; tok="${tok%[\"\']}"
    if [[ -z "$tok" ]]; then   # EPROG: an empty first operand (grep -r "" .env); QEND: see after_program
      if (( ${#ARGS[@]} )); then [[ "${raw%[)\}]}" == [\"\'] ]] && (( ! QEND )) && QEND=${#ARGS[@]}; else EPROG=1; fi
      continue
    fi
    if (( ! ddash )) && [[ "$tok" == "--" ]]; then ddash=1; continue; fi
    if (( ! ddash )) && [[ "$tok" != -* ]] && file_value "$verb" "$lasttok"; then   # an exclusion reads nothing
      [[ "$lasttok" == --exclude || "$lasttok" == --exclude-dir || "$tok" == '!'* ]] || OPTV+=("$tok")
      lasttok=""; continue
    fi
    lasttok="$tok"
    if (( ! ddash )) && [[ "$tok" == -* ]]; then FLAGS+=("$tok"); else ARGS+=("$tok"); ARAW+=("$raw"); fi
  done
  flagstr=" ${FLAGS[*]:-} "

  case "$verb" in
    cd)
      a="${ARGS[0]-}"
      # 0.2.4: also a variable bound to a literal earlier in the command (S=/tmp/x; cd $S)
      [[ "$a" == *'$'* ]] && { (( RESOLVE )) && a="$(resolve_word "$a")" || a=""; }
      if [[ -n "$a" && "$a" != *'$'* ]]; then EFF_CWD="$(abs_path "$a" "$EFF_CWD")"; else CWD_SURE=0; fi
      # a cd that fails leaves the shell where it was: past its && chain the cwd is unknown
      [[ -d "$EFF_CWD" ]] || { [[ "$SEP_A" == "&&" ]] && CD_MAYFAIL=1 || CWD_SURE=0; }
      (( TOPLEVEL && PD == 0 && BR == 0 )) && [[ "$seg" != *[\(\)\{\}]* ]] || CWD_SURE=0 ;;   # in a block or subshell: not followed

    pushd|popd) CWD_SURE=0 ;;   # 0.2.4: the directory stack is not followed

    git)
      if (( PUSH_N + MERGE_N )) && git_granted "${T[@]}"; then
        [[ "$GOP" == push ]] && PUSH_OK=$((PUSH_OK + 1))
        [[ "$GOP" == merge ]] && MERGE_OK=$((MERGE_OK + 1))
      fi
      if [[ " ${T[*]} " == *" worktree remove "* ]]; then
        WT_SEG=$((WT_SEG + 1))
        (( ! XARGS )) && worktree_scratch "${T[@]:1}" && WT_OK=$((WT_OK + 1))
      fi ;;

    claude)
      n="$(unquote "$seg" | grep -Eo -- "$CLAUDE_RE" | wc -l)"
      if (( ! n )); then   # a word an expansion or glob could turn into an option ($X, ''*, "-"$X)
        shell_words "${T[@]:1}"
        skip=0
        for w in "${WORDS[@]}"; do
          if (( skip )); then skip=0; continue; fi
          if [[ "$w" =~ ^([0-9]*|\&)[\<\>] ]]; then            # > out-$N.txt is no argument
            [[ "$w" =~ ^([0-9]*|\&)[\<\>]{1,3}[\&\|]?$ ]] && skip=1; continue
          fi
          # 0.2.4: a variable bound to a literal absolute path earlier in the command is
          # that path (claude -p --plugin-dir "$S/p" asked); any other value (a subcommand
          # such as plugin, an option, a glob) still counts
          [[ "$w" == *'$'* ]] && (( RESOLVE )) && r="$(resolve_word "$w")" && [[ "$r" == /* && "$r" != *[\*\?\[]* ]] && continue
          word_scan "$w"; (( DYNU )) || { (( DYN )) && [[ "$U" == [-\$\`]* ]]; } || continue   # 'hi'$X, "$X", "-"$X
          n=1; break
        done
      fi
      CLAUDE_SEG=$((CLAUDE_SEG + n))
      (( n )) && claude_granted "${T[@]:1}" && CLAUDE_OK=$((CLAUDE_OK + n)) ;;

    shutdown|reboot|poweroff|halt|mkfs|mkfs.*|wipefs|fdisk|sfdisk|parted)
      deny "host power or disk-level destructive command ($verb)." ;;

    rm|unlink|shred)
      recursive=0
      [[ "$flagstr" =~ [[:space:]]-[a-zA-Z]*[rR] || "$flagstr" == *" --recursive "* ]] && recursive=1
      if (( XARGS )); then
        for i in "${!PROT_PATH[@]}"; do
          [[ "${PROT_CLASS[$i]}" == immutable || "${PROT_CLASS[$i]}" == appendonly ]] || continue
          [[ "$FLAT" == *"${PROT_PATH[$i]}"* ]] && deny "deleting files from a generated list that involves protected path ${PROT_PATH[$i]}."
        done
        case "$(classify_path "$EFF_CWD")" in immutable|appendonly) deny "deleting files from a generated list inside a protected directory." ;; esac
        ask_later "delete with targets from xargs (not inspectable)."
      fi
      for (( ai = 0; ai < ${#ARGS[@]}; ai++ )); do
        a="${ARGS[ai]}"
        [[ -z "$a" ]] && continue
        if (( recursive )) && brace_word "${ARAW[ai]}"; then UNRESOLVED+=("$a"); continue; fi   # 0.2.4
        OWN_TRAV=0; [[ "$a" == */ || "$a" == */. ]] && OWN_TRAV=1
        if [[ "$a" == *'$'* || "$a" == *'`'* ]]; then
          if (( RESOLVE )) && r="$(resolve_word "$a")"; then
            a="$r"; [[ -z "$a" ]] && continue
          elif (( RESOLVE )) && fv="$(for_expand "$a")"; then   # 0.2.4: each value of a for list
            while IFS= read -r r; do
              [[ -z "$r" ]] && continue
              if [[ "$r" == *[\*\?\[]* ]]; then UNRESOLVED+=("$a"); break; fi
              p="$(abs_path "$r" "$EFF_CWD")"
              if (( recursive )); then check_recursive_delete "$p" "$a"; else check_target "$p" "delete"; fi
            done <<<"$fv"
            continue
          else
            if (( recursive )); then
              if (( RESOLVE )) && { hint_own "$a" || var_hint_own "$a"; }; then
                REDIRECTS+=("$a")
              else
                UNRESOLVED+=("$a")   # 0.2.4: the agent rewrites it (below); the owner cannot see more
              fi
            fi
            continue
          fi
        fi
        if [[ "$a" == *[\*\?\[]* ]]; then
          p="$(abs_path "$(glob_base "$a")" "$EFF_CWD")"
          if (( recursive )); then
            sd="$(OWN_TRAV=1 scratch_decision "$p")"
            case "$sd" in
              allow) continue ;;
              deny)  deny "recursive wildcard delete in the shared scratch root ('$a')." ;;
              ask)   ask_later "recursive wildcard delete in another session's scratch ('$a')."; continue ;;
            esac
            check_target "$p" "wildcard delete"
            d="$(depth_of "$p")"
            if (( d <= 1 )); then
              if [[ "$p" == /tmp ]] && [[ "$(basename -- "$a")" != claude-* ]]; then ask_later "recursive wildcard delete in /tmp ('$a')."; continue; fi
              deny "recursive wildcard delete near the filesystem root ('$a')."
            fi
            (( d == 2 )) && { path_under "$p" /tmp && { ask_later "recursive wildcard delete '$a'."; continue; }; deny "recursive wildcard delete in shallow path '$a'."; }
            if path_under "$p" "$EFF_CWD" && [[ "${p%/}" != "${EFF_CWD%/}" ]] && { [[ -z "$GIT_TOP" ]] || [[ "${p%/}" != "${GIT_TOP%/}" ]]; }; then
              continue   # e.g. rm -rf build/* inside the working tree
            fi
            ask_later "recursive wildcard delete '$a'."
          else
            check_target "$p" "wildcard delete"
          fi
          continue
        fi
        p="$(abs_path "$a" "$EFF_CWD")"
        if (( recursive )); then check_recursive_delete "$p" "$a"; else check_target "$p" "delete"; fi
      done
      OWN_TRAV=0 ;;

    find)
      if [[ "$seg" =~ -delete || "$seg" =~ -exec(dir)?[[:space:]]+(sudo[[:space:]]+)?rm ]]; then
        roots=()
        for tok in "${T[@]:1}"; do
          tok="${tok#[\"\']}"; tok="${tok%[\"\']}"
          [[ "$tok" == -* || "$tok" == '(' || "$tok" == '!' ]] && break
          roots+=("$tok")
        done
        ((${#roots[@]})) || roots=(".")
        filtered=0; [[ "$seg" =~ [[:space:]]-(name|iname|path|ipath|regex|iregex)[[:space:]] ]] && filtered=1
        for r in "${roots[@]}"; do
          p="$(abs_path "$r" "$EFF_CWD")"
          [[ "$(scratch_decision "$p")" == allow ]] && continue
          check_target "$p" "find -delete"
          if (( filtered )) && path_under "$p" "$EFF_CWD"; then continue; fi
          ask_later "bulk delete via find in '$p'."
        done
      fi ;;

    mv)
      n=${#ARGS[@]}
      if (( n >= 2 )); then
        for a in "${ARGS[@]:0:n-1}"; do
          [[ -z "$a" || "$a" == *'$'* ]] && continue
          p="$(abs_path "$a" "$EFF_CWD")"
          [[ "$(basename -- "$p")" == ".git" ]] && deny "moving git metadata '$p'."
          check_target "$p" "move"
        done
        dest="${ARGS[n-1]}"
        [[ "$dest" != *'$'* ]] && check_write_dest "$(abs_path "$dest" "$EFF_CWD")" "mv" 0 "${ARGS[@]:0:n-1}"
      fi ;;

    cp|install|ln)
      n=${#ARGS[@]}
      if (( n >= 2 )); then
        dest="${ARGS[n-1]}"
        rec=0; [[ "$flagstr" =~ [[:space:]]-[a-zA-Z]*[rRa] || "$flagstr" == *" --recursive "* || "$flagstr" == *" --archive "* ]] && rec=1
        [[ "$dest" != *'$'* && "$dest" != *:* ]] && check_write_dest "$(abs_path "$dest" "$EFF_CWD")" "$verb" "$rec" "${ARGS[@]:0:n-1}"
      fi ;;

    rsync|scp)
      OPS=(); skipnext=0
      for a in "${ARGS[@]:-}"; do         # redirections are not operands
        (( skipnext )) && { skipnext=0; continue; }
        [[ "$a" =~ ^[0-9]*\>+\|?$|^\&\>+$ ]] && { skipnext=1; continue; }
        [[ "$a" =~ ^[0-9]*\>|^\&\> ]] && continue
        [[ -n "$a" ]] && OPS+=("$a")
      done
      ARGS=("${OPS[@]}")
      n=${#ARGS[@]}
      if (( n >= 2 )); then
        dest="${ARGS[n-1]}"
        # user@host:path, host:path ($HOST:path too) or rsync:// as the destination copies to another machine.
        [[ "$dest" == rsync://* || ( "$dest" =~ ^[^/]*: && "$dest" != .* ) ]] \
          && ask_later "$verb to a remote host ('$dest') publishes files outside this machine."
        if [[ "$dest" != *'$'* && "$dest" != *:* ]]; then
          dp="$(abs_path "$dest" "$EFF_CWD")"; cls="$(classify_path "$dp")"
          if [[ "$flagstr" == *"--delete"* ]] && [[ -n "$cls" ]]; then
            deny "rsync --delete into protected path $(matched_prefix "$dp")."
          fi
          if [[ "$cls" == appendonly ]]; then
            [[ "$flagstr" == *"--ignore-existing"* ]] || ask_later "rsync into evidence directory '$dp' may overwrite existing files (use --ignore-existing)."
          else
            check_write_dest "$dp" "$verb" 1 "${ARGS[@]:0:n-1}"
          fi
        fi
      fi ;;

    touch|truncate|gzip|gunzip|bzip2|xz|unxz|zstd)
      for a in "${ARGS[@]:-}"; do
        [[ -z "$a" || "$a" == *'$'* ]] && continue
        p="$(abs_path "$a" "$EFF_CWD")"
        if [[ "$verb" == touch && "$(classify_path "$p")" == appendonly && ! -e "$p" ]]; then continue; fi
        check_target "$p" "$verb"
      done ;;

    dd)
      for a in "${ARGS[@]:-}"; do
        [[ "$a" == of=* ]] || continue
        p="${a#of=}"; [[ "$p" == /dev/* ]] && deny "dd onto a device."
        check_target "$(abs_path "$p" "$EFF_CWD")" "dd write"
      done ;;

    tar)
      mode="${FLAGS[*]:-} ${ARGS[0]:-}"
      prev=""
      for tok in "${T[@]:1}"; do
        tok="${tok#[\"\']}"; tok="${tok%[\"\']}"
        if [[ "$prev" == "-C" || "$prev" == "--directory" ]] && [[ "$mode" =~ (^|[[:space:]])-?[a-zA-Z]*x|--extract ]]; then
          check_target "$(abs_path "$tok" "$EFF_CWD")" "tar extract into"
        fi
        if [[ "$prev" =~ ^-[a-zA-Z]*f$ || "$prev" == "--file" ]] && [[ "$mode" =~ (^|[[:space:]])-?[a-zA-Z]*[cruA]|--create|--append|--update ]]; then
          check_write_dest "$(abs_path "$tok" "$EFF_CWD")" "tar create" 0 "$tok"
        fi
        prev="$tok"
      done ;;

    chmod|chown|chgrp|setfacl)
      rec=0; [[ "$flagstr" =~ [[:space:]]-[a-zA-Z]*R || "$flagstr" == *" --recursive "* ]] && rec=1
      for a in "${ARGS[@]:-}"; do
        [[ -z "$a" || "$a" == *'$'* ]] && continue
        [[ "$a" != */* && "$a" != .* && ! -e "$(abs_path "$a" "$EFF_CWD")" ]] && continue  # mode/owner operand
        p="$(abs_path "$a" "$EFF_CWD")"
        check_target "$p" "$verb"
        if (( rec )); then
          d="$(depth_of "$p")"
          (( d <= 1 )) && deny "recursive $verb on top-level path '$p'. No mass chown/chmod."
          (( d == 2 )) && ask_later "recursive $verb on '$p'."
        fi
      done
      if [[ "$seg" =~ (^|[[:space:]])0?777([[:space:]]|$) ]]; then
        # 0.2.4: not for paths inside this session's own temporary workspace (its root is
        # private, mode 700, so nobody else reaches them); never for the root itself
        own=0
        if [[ "$verb" == chmod && ${#ARGS[@]} -ge 2 && "${ARGS[0]}" =~ ^0?777$ ]]; then
          own=1
          for (( ai = 1; ai < ${#ARGS[@]}; ai++ )); do
            # chmod follows a symlink and the shell expands globs and braces: a plain path from
            # a directory the guard knows; after a symlink maker it must exist now as itself
            a="${ARGS[ai]}"; [[ "${ARAW[ai]}" != *[\*\?\[\{]* ]] || { own=0; break; }
            [[ "$a" == *'$'* ]] && { a="$(resolve_word "$a")" || { own=0; break; }; }
            [[ -n "$a" && "$a" != *[\*\?\[\{]* ]] && { [[ "$a" == /* ]] || (( CWD_SURE && PWD_FREE )); } || { own=0; break; }
            p="$(abs_path "$a" "$EFF_CWD")"; d="$(own_temp_root "$p")" && [[ "$p" != "$d" ]] \
              && OWN_TRAV=1 own_scratch "$p" || { own=0; break; }
          done
        fi
        (( own )) || ask_later "chmod 777."
      fi ;;

    sed|perl)
      if [[ "$flagstr" =~ [[:space:]]-[a-zA-Z]*i || "$flagstr" == *" --in-place"* ]]; then
        for a in "${ARGS[@]:$(after_program "$verb")}"; do   # the script is not a file (0.2.3: also when it has spaces)
          [[ -z "$a" || "$a" == *'$'* ]] && continue
          check_target "$(abs_path "$a" "$EFF_CWD")" "in-place edit"
        done
      else
        check_env_read "$verb"
      fi ;;

    tee|sponge)
      append=0; [[ "$flagstr" == *" -a "* || "$flagstr" == *" --append "* ]] && append=1
      for a in "${ARGS[@]:-}"; do
        [[ -z "$a" || "$a" == *'$'* ]] && continue
        p="$(abs_path "$a" "$EFF_CWD")"; cls="$(classify_path "$p")"
        if [[ "$cls" == appendonly ]]; then
          (( append )) || { [[ -f "$p" ]] && deny "overwriting existing evidence file '$p' with tee (use tee -a or a new file)."; }
        elif [[ -n "$cls" ]] || is_git_internal "$p" || is_claude_settings "$p"; then
          check_target "$p" "write"
        fi
      done ;;

    sqlite3)
      for a in "${ARGS[@]:-}"; do
        [[ "$a" == *.db || "$a" == *.sqlite || "$a" == *.sqlite3 ]] || continue
        p="$(abs_path "$a" "$EFF_CWD")"; cls="$(classify_path "$p")"
        [[ -z "$cls" ]] && continue
        if [[ "$flagstr" != *" -readonly "* ]]; then
          if [[ "$cls" == production ]]; then
            ask_later "sqlite3 on production database '$p' without -readonly."
          else
            deny "sqlite3 on protected database '$p' without -readonly (even reads can write journals)."
          fi
        fi
      done ;;

    cat|less|more|head|tail|bat|nl|xxd|strings|od|tac|base64|awk|sort|uniq|diff|cut|tr|jq|grep|egrep|rg)
      check_env_read "$verb" ;;
  esac

  check_redirects "$seg"
done

# A covered call never covers another one: both counts must be covered.
if (( CLAUDE_N > CLAUDE_OK || CLAUDE_SEG > CLAUDE_OK )); then
  ask_later "resuming or continuing a Claude session, choosing its session id, or starting one without hooks or permission checks (--bare, --safe-mode, --restricted, --settings, --setting-sources, a permission mode or bypass), from a tool call (its prompt would reach the owner-authorization hook, or the guards would not run in it). For bounded smoke tests the owner can authorize this session with a prompt line 'ailab-authorize: nested-claude'; covered then: timeout <s> claude -p --resume <session id other than this session's>, without --continue, a permission bypass or environment changes."
elif (( CLAUDE_N )); then
  log_event guard-bash grant "nested claude run covered by an owner authorization" "$CMD"
fi
(( WT_N > WT_OK || WT_SEG > WT_OK )) && ask_later "removing a git worktree (only a worktree inside this session's temp workspaces, named by an absolute path, is removed without asking)."

# Push and merge: ask unless every call was verified against an owner grant.
if (( PUSH_N )); then
  if (( PUSH_OK >= PUSH_N )); then log_event guard-bash grant "git push covered by an owner authorization" "$CMD"
  else ask_later "git push: publishing requires explicit owner authorization (the owner can authorize it for this task with a prompt line 'ailab-authorize: push [branch=<name>]')."
  fi
fi
if (( MERGE_N )); then
  if (( MERGE_OK >= MERGE_N )); then log_event guard-bash grant "git merge covered by an owner authorization" "$CMD"
  else ask_later "git rebase/merge changes branch history; confirm this is the accepted merge step (or the owner authorizes merges into a branch for this task: 'ailab-authorize: merge [branch=<target>]')."
  fi
fi

# ---------------------------------------------------------------------------
# Recoverable denial (exit 2, stderr goes to Claude, no owner prompt). It comes
# before the asks: the rest of the command is checked again on the retry.
if ((${#REDIRECTS[@]})); then
  joined="$(printf "'%s' " "${REDIRECTS[@]}")"
  log_event guard-bash redirect "scratch cleanup: ${joined% }" "$CMD"
  printf '[ailab-engineering] SCRATCH_CLEANUP_REDIRECT: Unresolvable recursive deletion of %s. If this is task-owned scratch, resolve the absolute target and use "%s/scripts/scratch.sh" clean-path [--missing-ok] <path>... instead (it verifies each path is inside this session'"'"'s scratch, deletes it and writes a receipt). Do not request owner approval for routine scratch cleanup. If the target is not task-owned scratch, write its literal absolute path so the normal rules apply.\n' \
    "${joined% }" "$AILAB_PLUGIN_ROOT" >&2
  exit 2
fi
# 0.2.4: a recursive delete whose target the guard cannot see asked the owner, who sees no
# more than the guard. Recoverable as well: the agent rewrites the command so that the
# target is visible, and the normal rules (which ask the owner where it matters) apply.
if ((${#UNRESOLVED[@]})); then
  joined="$(printf "'%s' " "${UNRESOLVED[@]}")"
  log_event guard-bash redirect "unresolved recursive delete: ${joined% }" "$CMD"
  printf '[ailab-engineering] UNRESOLVED_DELETE_REDIRECT: the guard cannot see what %s will be, so it cannot check this recursive delete. Rewrite the command so that every target is visible and run it again, without asking the owner: write the literal absolute path; or bind it once earlier in the same command, outside if/while blocks (W=/abs/path; rm -rf -- "$W/x"), or as W=$(mktemp -d <scratch>/name.XXXXXXXX) used as "${W:?}"; for loops over plain words are followed. Task scratch: "%s/scripts/scratch.sh" clean-path <abs-path>. Do not switch to another way of deleting to avoid this check.\n' \
    "${joined% }" "$AILAB_PLUGIN_ROOT" >&2
  exit 2
fi
if (( STAGE_LIST )); then
  log_event guard-bash redirect "staging a generated list" "$CMD"
  printf '[ailab-engineering] GIT_STAGE_REDIRECT: the guard cannot see which paths a generated list stages. Do not ask the owner; stage them with "%s/scripts/wp-stage.sh" instead: <list> | wp-stage.sh --stdin (-z for NUL), wp-stage.sh <path>..., or wp-stage.sh --changed. It checks every path against the active work package (scope, protected and secret files, changes that were there before the work package) before it stages anything, prints what it left out, and verifies the staged set; --dry-run shows the result first. Without an active work package name the files: git add -- <file>...\n' \
    "$AILAB_PLUGIN_ROOT" >&2
  exit 2
fi
if ((${#ASKS[@]})); then
  joined="$(printf '%s ' "${ASKS[@]}")"
  emit_ask guard-bash "Owner confirmation needed: ${joined% }" "$CMD"
fi
exit 0
