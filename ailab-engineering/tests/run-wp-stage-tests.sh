#!/usr/bin/env bash
# wp-stage.sh (0.2.4): validated staging and committing for the active work package.
# Offline and deterministic: synthetic repositories in a private temp directory, no remotes.
#   bash tests/run-wp-stage-tests.sh
# Covers work packages of 1, 10, 70 and 200 changed files (each staging mode once), the
# exclusion of unrelated, pre-existing, protected and secret changes, and the refusals.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="$HERE/../plugins/ailab-engineering/scripts/wp-stage.sh"
T="$(mktemp -d /tmp/ailab-wpstage-test.XXXXXX)"
trap 'rm -rf -- "$T"' EXIT
mkdir -p "$T/home"
export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1 LC_ALL=C
export AILAB_GUARD_CONFIG="$T/home/protected-paths.conf" CLAUDE_PLUGIN_DATA="$T/data"
unset AILAB_DATA_DIR
git config --global user.name test; git config --global user.email test@example.invalid
git config --global init.defaultBranch main; git config --global advice.detachedHead false

pass=0 fail=0
check() { # <expected> <got> <name>
  if [[ "$1" == "$2" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); printf 'FAIL: %s\n  expected: %s\n  got:      %s\n' "$3" "$1" "$2"; fi
}
staged() { git diff --cached --name-only -z --no-renames | tr '\0' '\n' | sort; }
committed() { git show --name-only --format= HEAD | sort; }

# mkwp <dir> <id> [status] [tier] : a repository with an active work package and noise:
# a pre-existing in-scope change (src/pre.txt), unrelated changes, protected and secret files.
mkwp() {
  local d="$1" id="$2" st="${3:-IN PROGRESS}" tier="${4:-T2}" i
  mkdir -p "$d" && cd "$d" || exit 2
  git init -q .
  mkdir -p src/vendor docs other evidence tests .claude/wp
  for i in $(seq -w 1 220); do echo "base $i" >"src/f$i.txt"; done
  echo pre >src/pre.txt; echo v >src/vendor/lib.js; echo o >other/x.txt; echo g >docs/guide.md
  echo e >evidence/log.txt; echo t >tests/test_a.py
  printf '.claude/wp/ACTIVE\n' >.gitignore
  git add -- .gitignore src docs other evidence tests && git commit -q -m base
  echo "pre-existing" >>src/pre.txt; echo "unrelated" >>other/x.txt     # before the work package
  printf 'appendonly %s/evidence\n' "$d" >"$AILAB_GUARD_CONFIG"
  cat >".claude/wp/$id.md" <<EOF
# $id — synthetic work package
Status: $st
Tier: $tier   Type: feature   Size: M
Created: 2026-12-05   Repo HEAD at start: $(git rev-parse HEAD)
Progress: 1/2

## Scope (files/dirs that may change)
- \`src/\` — implementation
- \`docs/guide.md\`, \`tests/*.py\`
- evidence/ (protected: never staged)
## Out of scope
- \`src/vendor/\`
## Forbidden in this WP
- no push
EOF
  echo "$id" >.claude/wp/ACTIVE
  "$WS" baseline >/dev/null || echo "baseline failed"
}
# noise : changes the work package must never stage
noise() {
  echo "more" >>src/pre.txt                    # pre-existing and changed again since
  echo "vendored" >>src/vendor/lib.js          # out of scope
  echo "unrelated" >>other/x.txt               # pre-existing, out of scope
  echo "x" >>evidence/log.txt                  # protected (appendonly)
  echo "TOKEN=1" >src/.env                     # secret by name
  echo "k" >src/server.key
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n' >src/leak.txt
  printf '<<<<<<< HEAD\na\n=======\nb\n>>>>>>> x\n' >src/conflict.txt
}
NOISE='src/.env src/conflict.txt src/leak.txt src/pre.txt src/server.key src/vendor/lib.js other/x.txt evidence/log.txt'
# work <n> : n in-scope changes (modified, new, deleted in turn); prints their paths
work() {
  local i k=0 p
  for i in $(seq -w 1 220); do
    (( k < $1 )) || break
    p="src/f$i.txt"
    case $((k % 3)) in
      0) echo "changed" >>"$p" ;;
      1) rm -f -- "$p" ;;
      2) p="src/new $i.txt"; echo "new" >"$p" ;;
    esac
    echo "$p"; k=$((k + 1))
  done
}
leftover_ok() { # every noise path is still changed and nothing of it is staged or committed
  local p bad=""
  for p in $NOISE; do
    git status --porcelain=v1 -- "$p" | grep -q . || bad+=" $p(not changed)"
    git diff --cached --name-only -- "$p" | grep -q . && bad+=" $p(staged)"
    git show --name-only --format= HEAD | grep -qxF -- "$p" && bad+=" $p(committed)"
  done
  echo "${bad:-ok}"
}

# ---------------- representative work packages: 1, 10, 70, 200 files ----------------
for n in 1 10 70 200; do
  mkwp "$T/wp$n" "WP-$n"
  noise
  list="$(work "$n")"
  exp="$( { printf '%s\n' "$list"; echo ".claude/wp/WP-$n.md"; } | sort)"
  case $n in
    1)   out="$("$WS" "$list" .claude/wp/WP-1.md 2>&1)"; rc=$? ;;                                     # explicit paths
    10)  out="$(git status --porcelain=v1 | cut -c4- | "$WS" --stdin 2>&1)"; rc=$? ;;                   # a generated list
    70)  out="$( { git diff --name-only -z; git ls-files -o -z --exclude-standard; } | "$WS" --stdin -z 2>&1)"; rc=$? ;;
    200) out="$("$WS" --changed 2>&1)"; rc=$? ;;
  esac
  check 0 "$rc" "WP of $n file(s): exit status"
  check "$exp" "$(staged)" "WP of $n file(s): staged set equals the validated in-scope changes"
  git commit -q -m "WP-$n" && got=ok || got="commit failed"
  check ok "$got" "WP of $n file(s): local commit"
  check "$exp" "$(committed)" "WP of $n file(s): the commit holds exactly the validated paths"
  check ok "$(leftover_ok)" "WP of $n file(s): unrelated, pre-existing, protected and secret changes left out"
  if (( n > 1 )); then   # a generated list or --changed includes it; explicit paths do not
    grep -q "left out: src/pre.txt: already changed when WP-$n started and changed again since" <<<"$out" && got=ok || got="$out"
    check ok "$got" "WP of $n file(s): the report names the pre-existing change"
  fi
done
cd "$T/wp200" || exit 2
for r in "src/.env: secret" "src/server.key: secret" "src/leak.txt: private key" "src/conflict.txt: private key block or merge conflict" \
         "src/vendor/lib.js: outside the scope" "other/x.txt: outside the scope" "evidence/log.txt: protected path"; do
  grep -qF "left out: $r" <<<"$out" && got=ok || got="missing '$r'"
  check ok "$got" "report: $r"
done

# ---------------- details ----------------
mkwp "$T/d" "WP-D"
echo a >'src/a*b.txt'; echo b >src/aXb.txt; ln -s /etc/hostname src/link
"$WS" 'src/a*b.txt' >/dev/null
check 'src/a*b.txt' "$(staged)" "a glob character in a name is literal (src/aXb.txt not staged)"
"$WS" src/link >/dev/null
check "120000" "$(git ls-files -s -- src/link | cut -d' ' -f1)" "a symlink is staged as a link, its target is not read"
git restore --staged -- . >/dev/null 2>&1 || git rm -q --cached -- 'src/a*b.txt' src/link
echo x >"src/new"$'\n'"line.txt"
out="$("$WS" --changed --dry-run 2>&1)"
check "" "$(staged)" "--dry-run stages nothing"
grep -q 'control character' <<<"$out" && got=ok || got="$out"
check ok "$got" "a name with a newline is left out"
mkdir -p "$T/d/src/sub" && echo s >"$T/d/src/sub/s.txt" && cd "$T/d/src" || exit 2
"$WS" sub >/dev/null
check "src/sub/s.txt" "$(cd "$T/d" && staged)" "a directory argument relative to the current directory stages its changed files"
cd "$T/d" || exit 2
out="$("$WS" ../outside.txt /etc/hostname 2>&1)"; rc=$?
check "0 2" "$rc $(grep -c 'outside the repository' <<<"$out")" "paths outside the repository are left out"
"$WS" baseline >/dev/null 2>&1; check 3 $? "the baseline is recorded once"
check 1 "$(find .git/ailab-wp -name 'WP-D.baseline' | wc -l)" "the baseline is kept in the git directory, not the working tree"

# already staged changes must pass the same checks; the index is left as it was
git add -- other/x.txt 2>/dev/null; before="$(staged)"
out="$("$WS" src/sub/s.txt 2>&1)"; rc=$?
check "3 $before" "$rc $(staged)" "a staged out-of-scope change is refused and nothing is staged"
git restore --staged -- other/x.txt
: >.git/index.lock
"$WS" src/aXb.txt >/dev/null 2>&1; rc=$?
check "3 yes" "$rc $([[ -e .git/index.lock ]] && echo yes)" "a held index.lock refuses and is not removed"
rm -f .git/index.lock

# ---------------- refusals ----------------
mkwp "$T/r1" "WP-R1" "ACCEPTED"; echo c >>src/f001.txt
"$WS" src/f001.txt >/dev/null 2>&1; check "3|" "$?|$(staged)" "a closed work package refuses"
mkwp "$T/r2" "WP-R2" "PLANNED" "T3"; echo c >>src/f001.txt
"$WS" src/f001.txt >/dev/null 2>&1; check "3|" "$?|$(staged)" "a planned T3 work package refuses (the owner approves its plan first)"
mkwp "$T/r3" "WP-R3" "PLANNED" "T2"; echo c >>src/f001.txt
"$WS" src/f001.txt >/dev/null 2>&1; check "0|src/f001.txt" "$?|$(staged)" "a planned T2 work package stages"
mkwp "$T/r4" "WP-R4"; echo c >>src/f001.txt
sed -i -E 's/(Repo HEAD at start: )[0-9a-f]+/\1deadbeefdeadbeefdeadbeefdeadbeefdeadbeef/' .claude/wp/WP-R4.md
"$WS" src/f001.txt >/dev/null 2>&1; check "3|" "$?|$(staged)" "a Repo HEAD at start outside this history refuses (another repository)"
mkwp "$T/r5" "WP-R5"; echo c >>src/f001.txt; rm -f .claude/wp/ACTIVE
"$WS" src/f001.txt >/dev/null 2>&1; check "3|" "$?|$(staged)" "no active work package refuses"
mkwp "$T/r6" "WP-R6"; echo c >>src/f001.txt; sed -i '/^- `src\/` /d; /^- `docs/d; /^- evidence/d' .claude/wp/WP-R6.md
"$WS" src/f001.txt >/dev/null 2>&1; check "3|" "$?|$(staged)" "a Scope without repository paths refuses"
mkwp "$T/r7" "WP-R7" "DONE"; echo c >>src/f001.txt
"$WS" src/f001.txt >/dev/null 2>&1; check "3|" "$?|$(staged)" "a Status that is not open (DONE) refuses"
mkwp "$T/r8" "WP-R8"; echo c >>src/f001.txt
sed -i '/^## Scope/,/^## Out of scope/c\## Scope (files/dirs that may change)\n- `*`\n## Out of scope' .claude/wp/WP-R8.md
"$WS" src/f001.txt >/dev/null 2>&1; check "3|" "$?|$(staged)" "a Scope of a bare glob (- \`*\`) names no path and refuses"

# without a baseline only files named one by one are staged
mkwp "$T/nb" "WP-NB"; rm -f -- "$(git rev-parse --git-path ailab-wp/WP-NB.baseline)"
echo c >>src/f001.txt; echo d >>src/f002.txt
"$WS" --changed >/dev/null 2>&1; check "3|" "$?|$(staged)" "no baseline: --changed refuses"
printf 'src/f001.txt\n' | "$WS" --stdin >/dev/null 2>&1; check "3|" "$?|$(staged)" "no baseline: --stdin refuses"
out="$("$WS" src 2>&1)"; rc=$?
check "0|" "$rc|$(staged)" "no baseline: a directory argument stages nothing"
grep -q 'left out: src: a directory, and WP-NB has no baseline' <<<"$out" && got=ok || got="$out"
check ok "$got" "no baseline: the report names the directory"
out="$("$WS" src/f001.txt 2>&1)"; rc=$?
check "0|src/f001.txt" "$rc|$(staged)" "no baseline: a named file is staged"
grep -q 'note: WP-NB has no baseline' <<<"$out" && got=ok || got="$out"
check ok "$got" "no baseline: the note is printed"

# more secret names; the content check is repeated on the staged blob
mkwp "$T/sc" "WP-SC"
echo t >src/.npmrc; echo t >src/.git-credentials; echo t >src/id.ppk
out="$("$WS" --changed --dry-run 2>&1)"
check 3 "$(grep -cE 'left out: src/(\.npmrc|\.git-credentials|id\.ppk): secret' <<<"$out")" "npmrc, git-credentials and ppk files are secrets"
git config filter.inject.clean "printf '%s\n' '-----BEGIN RSA PRIVATE KEY-----'; cat"
printf 'src/f00*.txt filter=inject\n' >.git/info/attributes
echo c >>src/f003.txt
"$WS" src/f003.txt >/dev/null 2>&1; rc=$?
check "4|" "$rc|$(staged)" "a private key block that appears only in the staged blob refuses and stages nothing"
rm -f .git/info/attributes

cd "$T" || exit 2
"$WS" --changed >/dev/null 2>&1; check 3 $? "outside a git working tree refuses"

# ---------------- a task-owned worktree has its own baseline ----------------
cd "$T/wp10" || exit 2
git worktree add -q "$T/wt" -b dev/wt >/dev/null 2>&1
cd "$T/wt" && mkdir -p .claude/wp && cp "$T/wp10/.claude/wp/WP-10.md" .claude/wp/ 2>/dev/null
echo WP-10 >.claude/wp/ACTIVE
"$WS" baseline >/dev/null 2>&1
check 1 "$(find "$T/wp10/.git/worktrees" -name 'WP-10.baseline' | wc -l)" "a worktree's baseline lives in its own git directory"
echo w >>src/f100.txt
"$WS" src/f100.txt >/dev/null 2>&1 && git commit -q -m wt && got="$(committed)" || got=failed
check "src/f100.txt" "$got" "staging and committing in a task-owned worktree"

printf '%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
