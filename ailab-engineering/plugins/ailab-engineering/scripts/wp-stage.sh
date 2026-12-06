#!/usr/bin/env bash
# Validated staging for the active work package (0.2.4).
#
# The work package the owner started (.claude/wp/ACTIVE, its file .claude/wp/<ID>.md) is the
# approved scope: its "## Scope" list. This script stages the changes of that scope without
# asking the owner about each file, and only after every path passed the checks below; a path
# that fails is left out and named. Nothing is staged when a check cannot be made.
#
# Usage, inside the repository (paths as `git add` takes them: relative to the current directory):
#   wp-stage.sh baseline                   record the paths already changed when the work
#                                          package starts (once; kept in the git directory)
#   wp-stage.sh [--dry-run] <path>...      stage these paths (a directory: its changed files)
#   wp-stage.sh [--dry-run] --changed      stage every changed path that passes the checks
#   <list> | wp-stage.sh [--dry-run] --stdin [-z]   stage a generated list: lines (a line in
#                                          git's "quoted" form is unquoted) or, with -z, NUL
#
# Checks, all made before anything is staged:
#   work package  .claude/wp/ACTIVE names an existing work package of this repository whose
#                 Status is PLANNED (not for T3: the owner approves that plan first), IN
#                 PROGRESS or REVIEW; its "Repo HEAD at start" is in the history of HEAD
#   path          inside this repository, changed according to git status, no control
#                 characters, not .git, not a nested repository or submodule
#   scope         under an entry of "## Scope" and of none in "## Out of scope" (the work
#                 package file itself is in scope); entries are `backticked` paths or the
#                 first word of a list line; a trailing / or a glob (*, ?) is allowed, an
#                 entry of glob characters alone (*) is not
#   protection    no protected path (protected-paths.conf), no secret or key file by name, no
#                 private key block or merge conflict marker in the content (checked again in
#                 the staged blobs)
#   unrelated     a path that was already changed when the baseline was recorded is left out
#                 (unchanged since: not this work package's change; changed since: the owner
#                 decides); without a baseline only named files are staged (no --changed,
#                 --stdin or directory)
#   index         changes that are already staged must pass the same checks
# Staging happens in a copy of the index; the copy replaces the index (under git's own
# index.lock, held from the copy on) only when it differs from the index exactly in the
# validated paths, each with the validated content.
# Exit: 0 staged, or nothing to stage | 2 usage | 3 refused, nothing staged | 4 the staged set
#       did not match, nothing staged

set -u
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

die()    { printf 'wp-stage: %s\n' "$*" >&2; exit 2; }
refuse() { printf 'wp-stage: REFUSED: %s. Nothing was staged.\n' "$*" >&2; exit 3; }
g() { git -c safe.directory='*' -c core.quotepath=off "$@"; }

mode=stage dry=0 nul=0 changed=0 stdin=0 args=()
[[ "${1:-}" == baseline ]] && { mode=baseline; shift; }
while (( $# )); do
  case "$1" in
    --dry-run) dry=1 ;;
    --changed) changed=1 ;;
    --stdin) stdin=1 ;;
    -z) nul=1 ;;
    -h|--help) sed -n '2,37p' "$0"; exit 0 ;;
    --) shift; args+=("$@"); break ;;
    -*) die "unknown option $1" ;;
    *) args+=("$1") ;;
  esac
  shift
done
[[ "$mode" == baseline && $((dry + changed + stdin + ${#args[@]})) -gt 0 ]] && die "baseline takes no other arguments"

# --- repository and work package ---------------------------------------------------------
cwd="$(pwd -P)"
top="$(g rev-parse --show-toplevel 2>/dev/null)" || refuse "not inside a git working tree"
top="$(abs_path "$top" /)"
cd "$top" || refuse "cannot enter $top"
wp="$(head -n 1 .claude/wp/ACTIVE 2>/dev/null | tr -d '[:space:]')"
[[ "$wp" =~ ^[A-Za-z0-9._-]{1,80}$ ]] || refuse "no active work package in $top (.claude/wp/ACTIVE)"
wpf=".claude/wp/$wp.md"
[[ -f "$wpf" && ! -L "$wpf" ]] || refuse "the active work package file $wpf is missing"
# the baseline lives in the git directory of this working tree: per clone and worktree, never tracked
basefile="$(g rev-parse --path-format=absolute --git-path "ailab-wp/$wp.baseline")" || refuse "cannot locate the git directory"

# content_id <path> : the blob git would stage for the path, "deleted", or "other"
content_id() {
  if [[ -L "$1" ]]; then readlink -- "$1" | tr -d '\n' | g hash-object --stdin
  elif [[ -f "$1" ]]; then g hash-object -- "$1"
  elif [[ -e "$1" ]]; then echo other
  else echo deleted
  fi
}

# changed paths: tracked changes and untracked files that are not ignored (relative to the top)
CHANGED=()
while IFS= read -r -d '' rec; do CHANGED+=("${rec:3}"); done \
  < <(g status --porcelain=v1 -z --untracked-files=all --no-renames)

if [[ "$mode" == baseline ]]; then
  [[ -e "$basefile" ]] && refuse "$basefile exists: the baseline is recorded once, when $wp starts"
  mkdir -p -- "${basefile%/*}" || refuse "cannot create ${basefile%/*}"
  {
    printf '# wp-stage baseline of %s at HEAD %s, %s\n' "$wp" "$(g rev-parse -q --verify HEAD || echo none)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    for p in ${CHANGED[@]+"${CHANGED[@]}"}; do
      [[ "$p" == .claude/wp/* || "$p" == *[[:cntrl:]]* ]] && continue
      printf '%s\t%s\n' "$(content_id "$p")" "$p"
    done
  } >"$basefile" || refuse "cannot write $basefile"
  echo "baseline of $wp: $(($(wc -l <"$basefile") - 1)) path(s) already changed; they are not staged for $wp ($basefile)"
  exit 0
fi

# --- the work package must be open (the baseline is recorded before a T3 plan is approved) ---
status="$(sed -nE 's/^Status:[[:space:]]*([A-Z][A-Z ]*[A-Z]).*/\1/p' "$wpf" | head -n 1)"
tier="$(sed -nE 's/^Tier:[[:space:]]*(T[0-9]).*/\1/p' "$wpf" | head -n 1)"
case "$status" in
  "IN PROGRESS"|REVIEW) ;;
  PLANNED) [[ "$tier" == T3 ]] && refuse "work package $wp is T3 and PLANNED: the owner approves its plan first" ;;
  *) refuse "work package $wp is not open (Status: ${status:-none}; open is PLANNED, IN PROGRESS or REVIEW)" ;;
esac
start="$(sed -nE 's/.*Repo HEAD at start:[[:space:]]*([0-9a-f]{7,40}).*/\1/p' "$wpf" | head -n 1)"
if [[ -n "$start" ]] && g rev-parse -q --verify 'HEAD^{commit}' >/dev/null; then
  g merge-base --is-ancestor "$start" HEAD 2>/dev/null \
    || refuse "the Repo HEAD at start of $wp ($start) is not in the history of HEAD: another repository or branch"
fi

# --- scope --------------------------------------------------------------------------------
# entries <heading> : the paths of the list lines under "## <heading>"
entries() {
  awk -v h="$1" '
    /^## / { t = substr($0, 4); on = (t == h || index(t, h " ") == 1 || index(t, h "(") == 1); next }
    on && /^[[:space:]]*[-*][[:space:]]+/ {
      sub(/^[[:space:]]*[-*][[:space:]]+/, "")
      if (index($0, "`")) { n = split($0, a, "`"); for (i = 2; i <= n; i += 2) print a[i] }
      else print $1
    }' "$wpf" | sed -E 's/[,;:.]$//; s#^\./##; s#/+$##'
}
usable() { [[ "$1" =~ ^[A-Za-z0-9._/*?@+=-]+$ && "$1" =~ [A-Za-z0-9] && "$1" != /* && "$1" != *..* && "$1" != . ]]; }
SCOPE=() OUT=()
while IFS= read -r e; do usable "$e" && SCOPE+=("$e"); done < <(entries "Scope")
while IFS= read -r e; do usable "$e" && OUT+=("$e"); done < <(entries "Out of scope")
((${#SCOPE[@]})) || refuse "\"## Scope\" in $wpf names no repository path"
# matches <path> <entry> : the path is the entry, lies below it, or matches its glob
matches() {
  [[ "$1" == "$2" || "$1" == "$2/"* ]] && return 0
  # shellcheck disable=SC2053  # an entry with * or ? is a glob on purpose
  [[ "$2" == *[\*\?]* ]] && [[ "$1" == $2 || "$1" == $2/* ]]
}
in_scope() {
  local e
  [[ "$1" == "$wpf" ]] && return 0
  for e in ${OUT[@]+"${OUT[@]}"}; do matches "$1" "$e" && return 1; done
  for e in "${SCOPE[@]}"; do matches "$1" "$e" && return 0; done
  return 1
}

declare -A BASE=()
if [[ -f "$basefile" ]]; then
  while IFS=$'\t' read -r id p; do
    [[ "$id" == \#* || -z "$p" ]] || BASE["$p"]="$id"
  done <"$basefile"
fi
load_protected_paths

secret_name() {
  case "${1##*/}" in
    .env.example|.env.sample|.env.template|.env.dist) return 1 ;;
    .env|.env.*|*.env|id_rsa|id_dsa|id_ecdsa|id_ed25519|*.pem|*.key|*.p12|*.pfx|*.ppk|*.jks|*.keystore) return 0 ;;
    .netrc|.pgpass|.npmrc|.pypirc|.git-credentials|credentials.json) return 0 ;;
  esac
  return 1
}

# why <path> : the reason the path may not be staged; nothing when it may
why() {
  local p="$1" a cls id
  [[ "$p" == *[[:cntrl:]]* ]] && { echo "control character in the name"; return; }
  [[ "/$p/" == */.git/* ]] && { echo "git internals"; return; }
  [[ "$p" == .claude/wp/ACTIVE ]] && { echo "work package bookkeeping (git-ignored)"; return; }
  in_scope "$p" || { echo "outside the scope of $wp"; return; }
  a="$top/$p"
  cls="$(classify_path "$a")"
  [[ -n "$cls" ]] && { echo "protected path ($cls: $(matched_prefix "$a"))"; return; }
  secret_name "$p" && { echo "secret or key file"; return; }
  [[ -d "$p" && ! -L "$p" ]] && { echo "nested repository or submodule: the owner stages it"; return; }
  if [[ -n "${BASE[$p]+set}" ]]; then
    id="$(content_id "$p")"
    if [[ "$id" == "${BASE[$p]}" ]]; then echo "already changed when $wp started, unchanged since: not this work package's change"
    else echo "already changed when $wp started and changed again since: the owner decides"; fi
    return
  fi
  if [[ -f "$p" && ! -L "$p" ]] && grep -Eq -e '-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----' -e '^(<<<<<<<|>>>>>>>) ' -- "$p" 2>/dev/null; then
    echo "private key block or merge conflict marker in the content"
  fi
}

# --- candidates ------------------------------------------------------------------------------
# unquote_c <line> : a path as git prints it quoted ("sp ace.txt", "\303\274.txt") -> the path
unquote_c() {
  local s="$1" o="" c i n
  if [[ ${#s} -lt 2 || "$s" != \"*\" ]]; then printf '%s' "$s"; return; fi
  s="${s:1:${#s}-2}"; n=${#s}
  for (( i = 0; i < n; i++ )); do
    c="${s:i:1}"
    if [[ "$c" == '\' ]]; then
      i=$((i + 1)); c="${s:i:1}"
      case "$c" in
        [0-3]) printf -v c '%b' "\\0${s:i:3}"; i=$((i + 2)) ;;
        n) c=$'\n' ;; t) c=$'\t' ;; r) c=$'\r' ;; a) c=$'\a' ;; b) c=$'\b' ;; f) c=$'\f' ;; v) c=$'\v' ;;
      esac
    fi
    o+="$c"
  done
  printf '%s' "$o"
}
declare -A ISCH=()
for p in ${CHANGED[@]+"${CHANGED[@]}"}; do ISCH["$p"]=1; done
REQ=()
if (( stdin )); then
  if (( nul )); then while IFS= read -r -d '' l; do REQ+=("$l"); done
  else while IFS= read -r l || [[ -n "$l" ]]; do [[ -n "$l" ]] && REQ+=("$(unquote_c "$l")"); done
  fi
fi
REQ+=(${args[@]+"${args[@]}"})
(( ${#REQ[@]} + changed )) || die "nothing to stage: give paths, --stdin or --changed"
# without a baseline a generated list could take in changes that were there before the work
# package: only the files named one by one
nobase=0; [[ -f "$basefile" ]] || nobase=1
(( nobase && (changed || stdin) )) \
  && refuse "$wp has no baseline (wp-stage.sh baseline, recorded when a work package starts), so changes made before it cannot be told apart: name this work package's files (wp-stage.sh <file>...)"

declare -A PICK=() WHY=()
if (( changed )); then for p in ${CHANGED[@]+"${CHANGED[@]}"}; do PICK["$p"]=1; done; fi
for r in ${REQ[@]+"${REQ[@]}"}; do
  r="${r%/}"; [[ -n "$r" ]] || r=/
  case "${r##*/}" in
    .|..|"") a="$(abs_path "$r" "$cwd")" ;;
    *) if [[ "$r" == */* ]]; then a="$(abs_path "${r%/*}" "$cwd")"; else a="$cwd"; fi
       a="${a%/}/${r##*/}" ;;         # the last component is not resolved: a symlink is staged as a link
  esac
  path_under "$a" "$top" || { WHY["$r"]="outside the repository $top"; continue; }
  rel="${a#"$top"}"; rel="${rel#/}"
  if [[ -n "$rel" && -n "${ISCH[$rel]+set}" ]]; then PICK["$rel"]=1; continue; fi
  (( nobase )) && { WHY["${rel:-.}"]="a directory, and $wp has no baseline: name its files"; continue; }
  hit=0                                   # a directory (or the top): its changed paths
  for p in ${CHANGED[@]+"${CHANGED[@]}"}; do
    if [[ -z "$rel" || "$p" == "$rel/"* ]]; then PICK["$p"]=1; hit=1; fi
  done
  (( hit )) || WHY["${rel:-.}"]="no change to stage"
done

OK=()
for p in "${!PICK[@]}"; do
  w="$(why "$p")"
  if [[ -n "$w" ]]; then WHY["$p"]="$w"; else OK+=("$p"); fi
done
if ((${#OK[@]})); then mapfile -t OK < <(printf '%s\n' "${OK[@]}" | LC_ALL=C sort); fi

# changes already staged go into the same commit: they must pass the same checks
while IFS= read -r -d '' p; do
  w="$(why "$p")"
  [[ -z "$w" ]] || refuse "the index already holds a staged change that fails the checks: $p ($w). Unstage it with git restore --staged -- <path>, or ask the owner"
done < <(g diff --cached --name-only -z --no-renames 2>/dev/null)

for p in "${!WHY[@]}"; do printf 'left out: %s: %s\n' "$p" "${WHY[$p]}"; done | LC_ALL=C sort
[[ -f "$basefile" ]] || echo "note: $wp has no baseline (wp-stage.sh baseline): changes made before it started are not told apart"
((${#OK[@]})) || { echo "nothing to stage for $wp"; exit 0; }
if (( dry )); then printf 'would stage: %s\n' "${OK[@]}"; echo "would stage ${#OK[@]} path(s) for $wp"; exit 0; fi

# --- stage into a copy of the index, verify, then replace the index ------------------------
idx="$(g rev-parse --path-format=absolute --git-path index)" || refuse "cannot locate the index"
lock="$idx.lock" tmp=""
( set -o noclobber; : >"$lock" ) 2>/dev/null || refuse "the index is locked ($lock): another git command is running"
trap 'rm -f -- ${lock:+"$lock"} ${tmp:+"$tmp"}' EXIT
trap 'exit 130' HUP INT TERM
tmp="$(mktemp "${idx%/*}/wp-stage-index.XXXXXX")" || refuse "cannot create a temporary index"
if [[ -f "$idx" ]]; then cp -- "$idx" "$tmp" || refuse "cannot copy the index"; else rm -f -- "$tmp"; fi
declare -A WANT=()
for p in "${OK[@]}"; do WANT["$p"]="$(content_id "$p")"; done
printf '%s\0' "${OK[@]}" | GIT_INDEX_FILE="$tmp" GIT_LITERAL_PATHSPECS=1 \
  g add --pathspec-from-file=- --pathspec-file-nul >/dev/null \
  || { echo "wp-stage: git add failed; nothing was staged" >&2; exit 4; }

# index entries: path -> "<mode> <blob> <stage>"
declare -A OLD=() NEW=()
while IFS= read -r -d '' rec; do OLD["${rec#*$'\t'}"]="${rec%%$'\t'*}"; done < <(g ls-files -s -z 2>/dev/null)
while IFS= read -r -d '' rec; do NEW["${rec#*$'\t'}"]="${rec%%$'\t'*}"; done < <(GIT_INDEX_FILE="$tmp" g ls-files -s -z)
bad=""
for p in "${!NEW[@]}"; do
  [[ "${NEW[$p]}" == "${OLD[$p]:-}" || -n "${WANT[$p]+set}" ]] || bad+=" $p (not validated)"
done
for p in "${!OLD[@]}"; do
  [[ -n "${NEW[$p]+set}" || -n "${WANT[$p]+set}" ]] || bad+=" $p (removed, not validated)"
done
for p in "${OK[@]}"; do
  e="${NEW[$p]:-}"
  if [[ "${WANT[$p]}" == deleted ]]; then [[ -z "$e" ]] || bad+=" $p (still in the index)"
  else
    read -r _ blob stage <<<"$e"
    [[ "${blob:-}" == "${WANT[$p]}" && "${stage:-}" == 0 ]] || bad+=" $p (content changed while staging)"
  fi
done
# the content check again, on the blobs that were staged (the files may have changed since)
files=()
for p in "${OK[@]}"; do [[ "${WANT[$p]}" == deleted ]] || files+=("$p"); done
if ((${#files[@]})); then
  while IFS= read -r -d '' p; do bad+=" $p (private key block or merge conflict marker in the staged content)"; done \
    < <(GIT_INDEX_FILE="$tmp" GIT_LITERAL_PATHSPECS=1 g grep --cached -l -z -E \
          -e '-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----' -e '^(<<<<<<<|>>>>>>>) ' -- "${files[@]}" 2>/dev/null)
fi
[[ -z "$bad" ]] || { echo "wp-stage: the staged set does not match the validated set:$bad. Nothing was staged." >&2; exit 4; }
cat -- "$tmp" >"$lock" && mv -f -- "$lock" "$idx" \
  || { echo "wp-stage: could not replace the index; nothing was staged" >&2; exit 4; }
lock=""
printf 'staged: %s\n' "${OK[@]}"
echo "staged ${#OK[@]} path(s) for $wp (git diff --cached --stat shows them)"
