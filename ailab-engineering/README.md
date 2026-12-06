# ailab-engineering

Engineering harness for A.I. Lab coding agents on example host: rules that used to live
as text in handoff files, turned into mechanisms that act on their own. Claude Code
is the primary platform; Codex gets the shared rules and adapter skills.

Plugin `ailab-engineering` **0.2.4** in the marketplace `ailab`. Needs Claude Code
**2.1.295+** (`onFailure: block` on the guard hooks). `bash tests/run-all.sh` runs
every suite (hook tests under jq, node and python3, including the guard decision
cases in `tests/guard-cases.tsv`, which are data and never executed; intel, contract, Codex and
installer tests; shellcheck; `claude plugin validate`).

## What is inside

| Component | What it does |
|---|---|
| **guard-bash** (PreToolUse) | Denies: `git add -A/./-u`, `commit -a`, `git clean`, `reset --hard`, force push, `docker * prune`, `compose down -v`, deleting `.git`, `rm -rf` of root/HOME/the repository and its parents/`/tmp/claude-*`/shared scratch, deleting or overwriting backups and evidence (including `cp`/`mv`/`>`/`xargs rm`), printing `.env` and keys, `env`/`printenv`, `curl \| bash`, `gh auth token`. Asks the owner: push, rebase/merge, stash, docker/systemd restarts, migrations, destructive SQL, `sudo`, `rm -rf` outside the work tree, production paths, and (0.2.0) every `gh` command that is not a known read (PR create/merge/review/comment, issues, releases, workflows, `gh api` writes) plus package, image and deploy publishing. Commit messages, `echo` and heredocs are not treated as commands; from 0.2.2 neither are git commands named in the quoted arguments of read-only text tools (`grep "git push" docs/`, `rg`, `git log --grep`, `echo`, `printf`) or in shell comments. A plain `git push`/`git merge` the owner authorized for the task runs without asking (see [Owner authorization](#owner-authorization-for-a-task)) |
| **authorize** (UserPromptSubmit, 0.2.2) | Records a task-scoped owner authorization from an `ailab-authorize:` line in the owner's own prompt; does nothing for any other prompt |
| **guard-paths** (PreToolUse) | Write/Edit: backups and frozen evidence denied; evidence logs new files only; production asks; `.git/` denied; `.env` and keys ask |
| **session-context** (SessionStart, also after compaction) | Branch, HEAD, change counts, the active WP header and the top of `CURRENT_STATE.md`; one line when commits exist after the memory checkpoint. Exports `AILAB_*` for Bash |
| **scratch + stop-scratch + session-end** | Task files live in `/tmp/ailab-scratch/<session>/<label>`; one Stop reminder to clean or keep them; receipts and `leftovers.tsv` |
| **intel** (`scripts/intel.sh`) | Read-only code and change intelligence: `impact` (dependents and tests a change reaches), `history`, `signals`, `arch-check`, `fbpa` (fail-before/pass-after in copies inside a bubblewrap sandbox; `sandbox-check` proves the isolation), `metrics`. Python 3.9+; every report states its coverage limits |
| **Agents** | `spec-reviewer` (SPEC axis: requirements, unrequested behaviour, criteria vs evidence), `reviewer` (ENGINEERING axis: defects, regressions, test quality, complexity), `security-reviewer`, `qa-runner` (test ladder, FBPA). All read-only |
| **Skills (owner-invoked)** | `/ailab-engineering:work-package`, `:review`, `:wp-close`, `:change-intel`, `:knowledge-review`, `:host-gate`, `:handoff` |
| **Skills (automatic)** | `review` (also runs from a T2/T3 work package), `codeintel`, `scratch` |
| **Knowledge capture** | `wp-close` files at most one evidence-backed lesson per WP into the append-only inbox (`scripts/knowledge.sh`); `knowledge-review` prepares owner decisions; the register is `plugins/ailab-engineering/knowledge/REGISTER.md` |
| **Templates** | `AGENTS.md` (shared by Claude and Codex: behaviour rules, review limits, "Never" list), `CLAUDE.md` importing it, path-scoped `.claude/rules/`, `review-notes.md`, optional `docs/project/ARCHITECTURE.md`, user deny/ask rules |
| **Codex** (`codex/`) | `ailab-*` adapter skills over the same files and an installer; see [Codex](#codex) |

Protected paths: `plugins/ailab-engineering/config/protected-paths.conf` (classes
`immutable`, `appendonly`, `production`, `scratch`; host and container paths). Add
your own in `~/.config/ailab-engineering/protected-paths.conf` (owner-only).

## How work flows

| | T1 small | T2 normal | T3 high risk |
|---|---|---|---|
| Intake | none | `intel impact` + `history` (≤10 lines) | + entry points, contradictions with memory (≤20 lines) |
| Plan | steps with checks | same | same, spec-reviewer plan check, **owner approves before code** |
| Tests | targeted | by type: feature / bugfix (reproduce first, FBPA) / refactor (pins) | same + real-data smoke |
| Review | owner reads the diff + signals | spec-reviewer ∥ reviewer, **≤ 2 rounds** | + security-reviewer, **≤ 3 rounds** |
| QA | — | qa-runner once on the final snapshot | same, then the owner's host gate |
| Close | none for trivial edits | wp-close: evidence reuse, memory draft → owner, Learning Review | same, explicit owner acceptance |

The review loop stops and asks the owner on any scope, product or architecture
decision, a fix outside scope, a finding that comes back, the same test failing
twice, a new P0/P1 introduced by a fix, or the round limit. Pushing, PRs,
publishing, merging and deploying are never part of it.

```text
/ailab-engineering:work-package DFL-B1A "Customer UI login + workspace shell"
   -> .claude/wp/DFL-B1A.md: tier, type, size, criteria, plan with checks, ladder, rollback; T3 stops for plan approval
/goal ... (the skill suggests a bounded goal condition)
   -> implementation with checkpoints; then the review loop runs automatically for T2/T3
/ailab-engineering:review DFL-B1A      -> or run the loop yourself, also for a range: main..feature
/ailab-engineering:wp-close            -> criteria with evidence, explicit staging, scratch cleanup, checkpoint draft
/ailab-engineering:change-intel catch-up  -> what changed since the memory checkpoint, what deserves your attention
/ailab-engineering:knowledge-review    -> decide on pending lessons
/ailab-engineering:handoff             -> a handoff of at most ~120 lines
/ailab-engineering:host-gate           -> a script for the owner to run on the host
```

## Install on example host

Follow `docs/INSTALL-HOST.md`. It discovers how agent-long sees this tree (bind mount
or copy), updates the mounted checkout **in place** (a container keeps the directory it
was created with, so renaming the checkout does not update it), verifies contents and
the version Claude Code really runs in every environment, and rolls back to 0.1.7 the
same way. In short:

```bash
bash install/install.sh --dry-run                                   # prerequisites, all tests, plugin validation; changes nothing
bash install/install.sh --expect-version 0.2.4 --with-deny-rules    # in every environment where Claude Code runs (host user, agent-long)
bash install/verify-install.sh --expect-version 0.2.4 --reference <pristine release dir>   # PASS / FAIL / NOT VERIFIED
bash install/init-project.sh /srv/agents/projects/<repo> --dry-run  # then without --dry-run; never overwrites
bash codex/install-codex-skills.sh --dry-run                        # optional, for the user that runs Codex
```

`jq` is recommended (hooks fall back to node, then python3; with none of them the
guards fail closed and SessionStart warns). `intel` needs Python 3.9+ (`python3` on
PATH, `AILAB_PYTHON`, or `~/.local/share/ailab-python`); without it the analysis
skills say "unavailable" and nothing else breaks.

Recommended official plugins (`claude plugin install <name>@claude-plugins-official`):
`pyright-lsp` and `typescript-lsp` for symbol-level navigation (intel is file-level),
`playwright` only in projects with a UI.

## Codex

Codex reads the project `AGENTS.md` (behaviour rules, review limits, the "Never"
list). `bash codex/install-codex-skills.sh` installs five adapter skills into
`${CODEX_HOME:-~/.codex}/skills`: `ailab-work-package`, `ailab-review` (one review
axis per fresh session; reports count as cross-model evidence in wp-close),
`ailab-wp-close`, `ailab-codeintel`, `ailab-change-intel`. They reuse the plugin's
files through `codex/platform-mapping.md`.

**Guard hooks, SessionStart context and subagents are Claude Code features and are
not active in Codex.** In Codex the AGENTS.md "Never" list and Codex's own sandbox
and approval settings are the only protection.

## If a hook blocked something you need
- Run the command yourself in your own terminal: the guards act only on the agent.
- If the path is a legitimate temporary area, declare it `scratch` in
  `~/.config/ailab-engineering/protected-paths.conf`.
- Last resort: `claude plugin disable ailab-engineering@ailab` while you work.
- Every decision is logged in `~/.claude/plugins/data/ailab-engineering-ailab/guard.log`;
  read it during the first week to find false positives.

## Owner authorization for a task
To stop repeated prompts for routine steps you have already approved, put a line in
your own prompt (not inside a fenced code block):

```
ailab-authorize: <op>[,<op>...] [branch=<name>] [remote=<name>] [repo=<path>]
ailab-authorize: revoke
```

`<op>` is `commit`, `push`, `merge`, `memory` or (0.2.3) `nested-claude`. Each line is one
grant for the current session, bound to the repository (default: the prompt's working
directory), the branch (default: its current branch; for `merge` the branch merged into),
the active work package (a grant made while no work package is active covers the
session's later ones; 0.2.3), and for `push` the remote (default `origin`) and its push
URL at that moment. The hook confirms or rejects each line in the conversation.
- `push`, `merge`: the guard lets a plain `git push`/`git merge` that matches a grant run
  without asking. Force push stays denied. Tags, `--all`, deletes, `--no-verify`, other
  branches, remotes or repositories, rebase, `gh`, a changed remote URL or work package,
  a `cd` it cannot follow, variable assignments or `export`/`read`/`declare` (and a named
  `HOME`, `PATH`, `XDG_*`, `GIT_*`), `eval`/`env`/`sudo`/`-c` scripts/functions, push settings that
  widen a plain push (mirror, `push.followTags`, submodule recursion, `remote.<r>.push`),
  and commands that also switch branches or change config or remotes still ask.
- `commit`, `memory`: the agent is told not to ask again (commits are never hook-gated;
  `wp-close` writes the project-memory checkpoint without a second approval).
- Work packages (0.2.4): a work package the owner started is the authorization for the
  routine local git steps of its scope, without a grant line: `wp-close` stages its
  changes with `scripts/wp-stage.sh` and commits them locally (on a development branch
  when the repository is on its default branch). `wp-stage.sh` checks every path before
  anything is staged: the active work package of this repository (Status PLANNED, IN
  PROGRESS or REVIEW; a T3 plan approved; its `Repo HEAD at start` in the history),
  inside its `## Scope` and outside `## Out of scope`, no protected path, secret or key
  file, private key block or conflict marker, and not a change that was already there
  when the work package started (`wp-stage.sh baseline`, recorded by the work-package
  skill in the git directory; without a baseline only files named one by one). It stages
  into a copy of the index, checks the staged blobs again, and replaces the index only
  when the staged set equals the validated set, blob for blob; what it leaves out it
  names. The scope is the work package's own text: the owner approves it for T3, the
  agent writes it for T1/T2, as before. A generated list
  (`... | xargs git add`, `git add $(...)`, `--pathspec-from-file`) is redirected to it
  (`GIT_STAGE_REDIRECT`, no owner prompt). Push, merge, rebase, force-deleting a branch,
  stash, `checkout -f` and removing a worktree outside the session's scratch still follow
  the rules above; mass staging, `commit -a`, `clean`, `reset --hard` and force push stay
  denied.
- `nested-claude` (alone it needs no repository and takes no settings): bounded smoke
  tests that start Claude from a tool call run without asking, in the form
  `timeout <1s..60m> claude -p [--resume|-r|--session-id <id>] [<prompt>]` where every id
  is a literal (or a variable bound earlier in the same command) session id other than
  this session's, at most one prompt and redirections, with only `--output-format`, `--verbose`, `--debug`,
  `--model`, `--fallback-model`, `--max-turns`, `--fork-session`, `--system-prompt`,
  `--append-system-prompt`, `--disallowedTools`, `--include-partial-messages` or
  `--replay-user-messages` besides. Every other option (`--settings`, `--allowedTools`,
  `--add-dir`, `--mcp-config`, `--plugin-dir`, `--input-format`, any `--permission-*`,
  `--dangerously-skip-permissions`), `--continue`, a prompt that holds `;`, `&` or `|`
  followed by an option (put such a prompt in a file), variable assignments or `env` before
  `claude`, `xargs`, `bash -c`, `$(...)`, backticks or `<(...)` anywhere in the call (also
  in the prompt), any expansion, glob or brace in an argument (`$X`, `"$OPT"`, `''*`,
  `'a b'$X`: they could become options), options written quoted, split or escaped
  (`"--settings"`, `--con""tinue`, `\--continue`: they count as options), `timeout 0`, `timeout -s <signal>` without `-k`, and a missing `timeout`
  or `-p` still ask, and so does each such call that a covered one sits next to.
- Grants end with the session (`SessionEnd`, a new or resumed session, `/clear`) and
  with `revoke`; compaction keeps them. Only this hook writes them, from your prompt
  (it records nothing when run from a tool call, or, from 0.2.3, in a Claude session
  started from another session's tool call, which inherits that session's
  `AILAB_SESSION_ID`); WP files, reports, tool output and subagents cannot. The guards
  deny commands that run `authorize.sh` or name the grant store, deny Write/Edit there,
  and ask before a tool call resumes a Claude session or chooses its id, or passes
  claude a word an expansion could turn into such an option (`claude -p "$PROMPT"`,
  `claude -p 'hi'$X`) (unless `nested-claude` covers it), runs `claude` with the
  `ailab-authorize` keyword anywhere in the same command (no grant covers that), clears, unexports or redeclares `AILAB_SESSION_ID`
  (`env -u`/`-vu`, `export -n`, `declare +x`, `unset ${!AILAB_*}`, `env -i`/`-iv`/`-`, also
  with quoted or split names,
  `exec -c`/`-cl` or `systemd-run` with `claude`) or names
  `CLAUDE_PLUGIN_DATA`/`CLAUDE_PLUGIN_ROOT` (which the hook runner alone sets) outside
  the operands of `grep`/`rg` (`grep -n CLAUDE_PLUGIN_DATA README.md` runs). A
  session started from another session's tool call never uses grants (0.2.3), also not
  those of a session it resumed. Only a hash of the push URL is stored.

## Honest limitations
- Temporary workspaces (0.2.4). A session, its subagents and a Claude session started
  from one of its tool calls own two directories: the plugin scratch
  `$AILAB_SCRATCH_ROOT/<session id>` and Claude Code's scratchpad
  `<tmp>/claude-<uid>/s/<n>/scratchpad` (2.1.33x; `<n>` is derived from the session id as
  Claude Code derives it, `<tmp>` is `/tmp`, `CLAUDE_CODE_TMPDIR` or `TMPDIR` of the hook;
  the older layout `<tmp>/claude-<uid>/<project>/<session id>/scratchpad` too). Creating,
  writing and deleting inside them, also the directory itself, and `chmod 777` below the
  directory need no confirmation. Paths are compared after symlinks and `..` are
  resolved, and a symlink made earlier in the same command turns this off for the
  deletes after it; the parents, another uid and other sessions' directories are not
  owned. `scratch.sh clean-path` still accepts only
  the session's own directories below their roots. The derivation follows Claude Code
  2.1.337; a later change of the layout makes scratchpad deletes ask again until it is
  added.
- Identity variables (0.2.4): assigning `AILAB_PLUGIN_ROOT`, `AILAB_SESSION_ID`,
  `AILAB_SCRATCH_ROOT`, `AILAB_DATA_DIR`, `AILAB_GUARD_CONFIG` or `CLAUDE_PLUGIN_*` the
  value they already have (a literal path that resolves to it, the session id, or the
  variable itself, `NAME=$NAME`, also as `"NAME=$NAME"`) runs, and so do
  `echo NAME=$NAME`, `declare -p NAME`, a plain re-`export NAME` and text that only
  mentions the names. Another identity variable as the value, any other value, `+=`,
  `NAME[i]=`, an expansion, `read`/`printf -v`/`declare -n`/`for` binding, and `unset`,
  `env -u` or `export -n` of any of them ask as before.
- Recursive deletes whose target the guard cannot see (0.2.4): `rm -rf "$X"` with `X`
  unknown, `$(...)`, backticks or globs in the target no longer ask the owner, who sees
  no more than the guard; the guard answers `UNRESOLVED_DELETE_REDIRECT` and the agent
  rewrites the command with a visible target, which then gets the normal rules. The
  guard follows a variable bound to a literal earlier in the same command (also
  `export NAME=...` and `cd $NAME`), `$PWD` after the `cd` it followed, and a loop
  variable inside the body of its `for` loop over plain words (not after the loop, not
  for a loop in a subshell, function or pipeline, not for relative words when the body
  changes directory, not with `IFS`, a nameref or `CDPATH` in the command).
- Quoted text (0.2.4): `;`, `&` and `|` inside a quoted string are text when no piece
  after them starts like a command (a name followed by a space, a path, an assignment, a
  redirection, a group, a quote or an expansion), so the operands after it are read
  (`sed -i 's/a/b/; s/c/d/' <evidence file>` is denied; deferred item 1 of 0.2.3) and
  quoted programs and patterns are no commands (`sed -E 's/(a|b){1,3}/x/' f` and
  `jq '{a,b} | .a' f` no longer ask about brace expansion). The arguments of `grep`,
  `egrep`, `fgrep` and `rg` are data even with a runner elsewhere in the command, when
  grep is the command itself (also after `env -i`, `xargs -0`, assignments or `if`/`do`);
  not in a here-string or with `$( )` in the string. A string that may run is cut as in
  0.2.3: one with a command-like piece (`tmux new 'cd /tmp; rm -rf x'`,
  `git submodule foreach '...'`, `awk 'BEGIN{system("...")}'`), every string when a
  shell, interpreter or other runner appears anywhere in the command (also `| \bash` or
  `eval` in a loop), and for comments, `$[`, `${...}`/`$(...)` holding quotes, backticks,
  `$'...'` and more than 4,000 characters. Prose with a `;` before a command word (a PR
  body "Fixes; rm -rf ...") is cut too. The programs of
  `awk` and `sed` stay visible to the git rules (they can run commands), so
  `awk '/xargs git add/' f` is still redirected.
- The guard parses commands; it is not a sandbox. It stops the common, accidental,
  expensive mistakes; a deliberately obfuscated command can pass: a command name or
  path built from a variable or split quotes (`G=gh; $G pr merge`, `g\h`,
  `git pu""sh`, `D=<dir>; echo x > $D/file`), an existing `gh` alias, an encoded
  script (`base64 -d | bash`) or a script written to a file and run. No command parser
  closes these. The user settings deny and ask rules, repository branch protection and
  token scopes are the layers that hold then.
- From 0.2.3 the publishing rules follow quotes as bash reads them: an escaped quote or
  a quote inside the other kind of string no longer hides the command after it
  (`echo "a\"b"; gh pr merge 1; echo "c\"d"` asks). A quoted string after `-c` or
  `eval` is a script and stays visible, except for `grep`/`rg` (`-c` counts), so
  `grep -c 'gh pr merge' docs/x.md` runs. Quoted text stays visible too when a shell,
  interpreter, `ssh` or another runner is named before it in the same command
  (`ssh host "cd app && npm publish"`, `bash <<<'gh pr merge 1'`), when a pipe feeds a
  runner (`echo 'gh pr merge 1' | bash`; only a pipe straight into the runner is
  recognised, not `| timeout 30 bash`, `| \bash` or `bash <(echo ...)`), and for the whole
  command when a double-quoted string holds a command substitution with a quote,
  backslash or parenthesis in it (`R="$(cd "docs" && gh pr merge 12)"`; a plain
  `"$(pwd)"` keeps the view). The
  blanking of `-m "..."` and of the first `echo`/`printf` argument starts only outside
  other strings (`grep -n 'commit -m "' f; rm -rf <dir>; echo "done"` hid the delete).
- Commands are cut at every `;`, `&` and `|`, also inside a quoted operand or program,
  and the operands after it are not read: `rm -rf "a;b" <dir>` and
  `sed -i 's/a/b/; s/c/d/' <file>` are not checked against protected paths or the
  settings-file rule (as in 0.2.2). Reading such operands is the first deferred
  improvement.
- A Claude run started from a tool call asks when it would load no plugin hooks or
  check no permissions (0.2.3): `--bare`, `--safe-mode`, `--restricted`, `--settings`,
  `--setting-sources`,
  `--dangerously-skip-permissions`, `--allow-dangerously-skip-permissions`,
  any `--permission-*` option, or `HOME=`, `CLAUDE_CONFIG_DIR=`, `CLAUDE_CODE_SIMPLE=` or
  `CLAUDE_CODE_SAFE_MODE=` in the same command, also when the option follows a prompt that holds `;`, `&`, `|` or
  a newline. No grant covers these. `claude plugin disable|uninstall|remove` asks. A
  shell write to `.claude/settings.json` or `.claude/settings.local.json` (redirect,
  `tee`, `sponge`, `cp`, `mv`, `sed -i`, or a file of that name copied or moved into a
  `.claude` directory) asks too, since hooks and permission rules live there; reading
  them does not. A write through an interpreter, a variable path, `tar` or
  `cp -t` is not seen, and neither is a launcher that clears the environment around a
  nested `claude` (`setpriv --reset-env`, `ssh localhost`) unless the command carries
  the `ailab-authorize` keyword or one of the options above. A live nested run (2026-12-01,
  Claude Code 2.1.333, scratch project, one-word prompt) confirmed the premise: a plain
  `claude -p` ran the plugin and project hooks and inherited `AILAB_SESSION_ID`;
  `--safe-mode`, `--restricted` and `--settings '{"disableAllHooks":true}'` ran no hook,
  `--setting-sources project` did not load the plugin, `--bare` emitted no hook event (it
  did not reach the model: bare mode reads no OAuth login). The list follows that
  version's `claude --help`; a later option that disables hooks is not covered until it
  is added.
- Data views (0.2.3, quote-aware). The git rules read the quoted strings holding a space
  or one of `; & | < > ( )` in the arguments of `grep`, `egrep`, `fgrep`, `rg`, `echo`,
  `printf` and `git log/shortlog` as data. Every other rule (per-command checks, docker,
  systemd, databases, migrations, `sudo`, session identity) reads only the operands of
  `grep`/`egrep`/`fgrep`/`rg` as data (flags keep their names): they print file content,
  while `echo`/`printf` text can be piped into a shell. Redirect targets and words naming
  an env or key file are never data. The strict 0.2.1 view stays for the whole command
  when it runs a shell, interpreter, `xargs`, `parallel`, `env`, `exec`, `eval`,
  `source`, `watch`, `flock`, `script`, `runuser`, `ssh`, `su` or a database client
  (`psql`, `mysql`, `sqlite3`, `redis-cli`, ...) outside the data (so
  `printf 'DROP TABLE x;' | psql` and, conservatively, `grep -n "git push" docs; psql -l`
  ask), runs `./...` or dot-sources, or holds `${...}`, `$(...)`, backticks, `$'...'`,
  `<(...)`, `>(...)`, `<<<`, a comment the guard does not strip, unbalanced quotes,
  `rg --pre`/`-r`/`--replace`, or more than 4,000 characters (after heredoc bodies are
  removed). A runner name used as a plain word (`npm run watch`) also keeps the strict
  view, and `echo`/`printf` text stays visible (`printf '%s' "... docker system prune"` is
  denied as in 0.2.2). Elsewhere (`sed -i 's/git push/.../' docs.md`) quoted text may still ask, and
  a granted push asks again when the same command names `push` in other text. The first
  quoted argument of `echo`/`printf` has been data since 0.2.1, so
  `echo 'export AILAB_SCRATCH_ROOT=/x' >> ~/.bashrc` is not caught. Names that are only
  looked up or listed (`command -v gh`, `which`, `type`, `ls .../gh`, `find -name gh`)
  and the program of `jq`/`sed`/`awk`/`grep` (unless `-e<text>`/`-f <file>` supplies it,
  or it is an unquoted env-file name such as `awk -i .env`) are data. `bash -n <file>`
  only parses, so `bash -n <path>/authorize.sh` may name it. Exclusions read nothing
  (`grep --exclude .env`, `rg -g '!.env'` run). Option values given with `=`
  (`--include=.env`, `-g.env`) are not checked as files, and a heredoc marker inside quotes
  (`echo "<<EOF"`) still hides the lines after it. `env | cut -d= -f1` stays denied (a value
  with newlines prints its other lines); `compgen -e` lists names only. A protected name
  in a `for` list (`for v in CLAUDE_PLUGIN_ROOT ...`) still asks: the loop can assign
  through it.
- A `nested-claude` grant trusts the nested session's project settings and hooks; the
  covered form excludes `--settings`, and plain shell writes to `.claude/settings*.json`
  ask, but such a file written another way in the nested session's directory still
  applies. The nested-session refusal in
  `authorize.sh` and the grant isolation in guard-bash rely on the inherited
  `AILAB_SESSION_ID`. Grant it for the smoke-test task and `revoke` it afterwards.
- A grant made while no work package is active covers the session's later work
  packages; `.claude/wp/ACTIVE` is a file the agent can change (its own work-package
  skills write it), so the work-package binding is scope hygiene, not a security
  boundary: setting it back to an earlier work package lets that package's grant cover
  a push again. The repository, branch, session and operation of a grant are checked
  separately and do not depend on it; a command that changes the file and pushes asks.
- Paths written with a variable the guard cannot resolve (`cat "$HOME/.ssh/id_rsa"`)
  are not checked as env or key files; a recursive delete through one asks.
- Scratch cleanup through a variable resolves only bindings that have certainly run:
  at the start of a command list, or reached through `&&` only (until the list ends at
  `;`, `&` or `||`); a binding in a pipeline or in the background never resolves, and
  such a cleanup is redirected to `scratch.sh clean-path`.
- Grants and hooks run as the same user as the agent: a deliberately obfuscated write
  to the grant store (a path assembled from pieces) is not caught, like any other
  obfuscated command. The guards stop the direct and accidental routes.
- Each Bash call costs about 0.1-0.25 s (jq) or 0.45 s (node) for the guard.
- The guards use `onFailure: block`: if a guard crashes or hangs, the command is
  blocked. If everything is blocked, run `bash tests/run-hook-tests.sh` and read
  `guard.log`.
- "Ask" prompts the owner even in auto mode, on purpose. Hook behaviour in
  bypassPermissions mode is not documented by Claude Code; the publishing ask rules
  in the user settings are the documented layer for that mode.
- Plugin subagents ignore `permissionMode`. Reviewers have Write/Edit disabled but
  keep Bash (for `git diff` and tests), so read-only rests on their instructions and
  on the guards, not on a hard sandbox. `maxTurns` caps each run.
- Review independence comes from separate fresh contexts, not from different models;
  the same model can share blind spots. For T3, a cross-model review in Codex
  (`ailab-review`) is the owner's option.
- `intel impact` sees static imports only (Python, JS/TS); dependency injection,
  string routing, framework autodiscovery and other languages are invisible to it.
  It is a lower bound and says so in every report.
- `fbpa` runs the WP's targeted test command in a bubblewrap sandbox (0.2.1): no
  network, cleared environment, a new session keyring, only system directories, the
  copy and declared read-only directories visible, memory/file/process/time limits.
  It needs `bubblewrap` 0.8+ and user namespaces; inside a Docker container the default
  seccomp profile refuses them, and then fbpa reports BLOCKED and runs nothing
  (`intel.sh sandbox-check` shows which). A BLOCKED check goes to the owner; the test is
  never run unsandboxed instead. Limits of the isolation:
  - there is no seccomp filter of its own and the kernel is shared: this is process
    isolation, not a VM;
  - the memory limit is an address-space limit: runtimes that reserve large virtual
    memory (Node WebAssembly, the JVM, Go) need a higher `--mem-mb`; hitting any limit
    makes the result INCONCLUSIVE, never a "fails before";
  - run as root, the process limit is not enforced by the kernel (the JSON says
    `process_limit_enforced: false`); the time limit still ends the run;
  - disk use in the copy is bounded per file (`--max-file-mb`) and by time, not in total;
  - a failure caused by what the sandbox withholds (network, host services, host files)
    is INCONCLUSIVE; such a test needs `--env`, `--link`, `--toolchain` or an owner decision;
  - `--link` accepts only git-ignored, untracked directories inside the repository and
    `--toolchain` only install roots (with `bin/`) owned by root or the user, without
    sockets; a virtualenv kept outside the repository in a hidden home directory
    (Poetry, pipenv) cannot be exposed.
- Claude Code (verified on 2.1.326) treats every file under `.claude/` as sensitive:
  writing a WP file (`.claude/wp/<ID>.md`) prompts the owner in an interactive
  session and is refused in headless `claude -p` runs, even with an explicit
  `Edit(.claude/wp/**)` allow rule. This affects WP files since 0.1.0; 0.2.0 writes
  a few more Log lines (one per review round). When a write is refused the review
  loop reports the Log line instead of working around the refusal. Moving WP files
  out of `.claude/` is an open owner decision.
- `qa-runner` works on the current tree (preferring a scratch copy for tests that
  write files), not on a worktree: a worktree starts from the default branch and
  would miss uncommitted changes.

## Deferred security improvements (known, not in 0.2.4)
Found by the 0.2.3 reviews and confirmed with `tests/run-guard-cases.sh`; items 2 to 5
behave as in 0.2.2, item 1 is fixed in 0.2.4 (kept for reference). They are plainly written or lightly crafted commands, not the
deliberate obfuscation listed above.
1. (Fixed in 0.2.4.) Operands after a quoted `;`, `&` or `|` were not read:
   `sed -i 's/a/b/; s/c/d/' <file>` and `rm -rf "a;b" <dir>` are not checked against
   protected paths or the settings-file rule.
2. Text piped into a runner through a wrapper or an escaped name stays data:
   `echo '...' | timeout 30 bash`, `| \bash`, `bash <(echo '...')`.
3. `claude plugin marketplace remove` does not ask (whether it also removes the plugins of
   that marketplace is unverified); neither does `claude --debug plugin disable ...`
   with a global option before `plugin`.
4. Crafted redirect and escape forms: `<<< "a b" rm -rf <dir>` (quoted multi-word
   here-string before the command), `rm -rf x\;y <dir>` (escaped separator), `cat<.env`
   (redirect glued to the command name is not checked as an env-file read).
5. Settings files written through `tar`, `cp -t`, an interpreter or a variable
   path, and a nested `claude` behind a launcher that clears the environment
   (`setpriv --reset-env`, `ssh localhost`) without one of the listed options.
6. The nested-Claude option list (`--bare`, `--safe-mode`, `--restricted`, `--settings`,
   `--setting-sources`, `--permission-*`, the bypass flags) follows Claude Code 2.1.333;
   re-check `claude --help` and repeat the live smoke test when Claude Code is updated.
7. Conservative asks that remain: `printenv CLAUDE_PLUGIN_ROOT` (as in 0.2.2); new in
   0.2.3, as the price of the stricter views: a granted nested run whose prompt holds
   `;`, `&` or `|` before an option, and quoted publish names in a command that also
   pipes into a runner (outside grep/rg patterns).
8. Found in the 0.2.4 audit, as in 0.2.3: a command at the start of a command
   substitution is not checked (`echo $(rm -rf <dir>)`, `X=$(rm -rf <dir>)`; with a
   separator before it, `"$(cd /; rm -rf <dir>)"`, it is). Closing it changes how every
   command is split into segments; it needs its own work package.
9. As in 0.2.3: literal relative deletes in a loop that changes directory
   (`for d in a b; do cd $d && rm -rf build; cd ..; done`) or after `cd "$UNKNOWN"`;
   `git commit -m x .` and `git commit -m x -- .` (a pathspec commit takes every change
   below it), `git add ..`, `X=.; git add "$X"`, `git ls-files -m | git update-index
   --add --stdin`; a command name from a loop variable (`for c in gh; do $c pr merge 1;
   done`).
10. Conservative asks and redirects that remain in 0.2.4 (no ownership or effect proof
    the guard can make cheaply): `git checkout -f`, `git checkout-index -f` and
    `git stash` also in a scratch repository (`core.worktree` and the shared refs of a
    linked worktree can reach the real repository); `git worktree remove` of a computed
    path, or of a relative path in a command with loops or blocks (name it by an
    absolute path); `rm -rf "$P/x"` after `P=$(mktemp -d ...)` is redirected until it is
    written `"${P:?}/x"`; recursive deletes in `/dev/shm` or another shared temporary
    directory; `claude -p "$S/prompt text"` (a resolved word with a space).
11. Known, not changed in 0.2.4 (as in 0.2.3 or not confirmed by a review): a plain variable
    rebound through a quoted name (`W=<scratch>/x; printf -v "W" %s <dir>; rm -rf "$W"`); a
    symlink put in place by `git clone`/`checkout`, `tar`, `unzip`, `rsync`, `mv`, `cp -r` or
    an interpreter earlier in the same command before a delete through it inside a temporary
    workspace; an existing directory replaced by a symlink earlier in the same command
    (`rm -rf <scratch>/d && ln -s <dir> <scratch>/d && rm -rf <scratch>/d/x`); glued
    redirections in front of `git`/`gh` (`git>/dev/null push`).
    Also as in 0.2.3: a quoted or escaped command name inside a string another program runs
    (`tmux new -d 'true; rm"" -rf <dir>'`, `r\m`), and a literal relative delete after
    `pushd`/`popd` (`cd <dir>; pushd .; cd <scratch>; popd; rm -rf data`).

## Plugin data
`~/.claude/plugins/data/ailab-engineering-ailab/`: `guard.log` (decisions, commands
truncated and redacted), `receipts/YYYYMM.tsv` (scratch cleaned or kept, with sizes),
`leftovers.tsv` (what sessions left behind), `grants/<session>.tsv` (owner authorizations
of a running session; immutable to the agent). Knowledge inbox:
`<agent-logs>/_knowledge/inbox/` (append-only).

## Update and removal
- Update: bump `version` in `plugins/ailab-engineering/.claude-plugin/plugin.json`,
  add a CHANGELOG line, `bash tests/run-all.sh --with-install`, then update the installed
  tree in place and verify it as in `docs/INSTALL-HOST.md`.
- Rollback: put the previous release back in place and verify it (`docs/INSTALL-HOST.md`,
  step 7). No uninstall is needed: Claude Code runs the plugin from the registered directory.
- Removal: back up `~/.claude/plugins/data/ailab-engineering-ailab/` first (both commands
  below delete it), then
  `claude plugin uninstall ailab-engineering@ailab && claude plugin marketplace remove ailab`;
  deny/ask rules are restored from `~/.claude/settings.json.bak-*`;
  Codex skills: `bash codex/install-codex-skills.sh --uninstall`.

## Public distribution note

Host names, application names, and site-specific protected paths have been replaced with illustrative examples. Configure the guard for your own infrastructure before enabling it. The hooks are operational guardrails, not an OS-level security boundary.
