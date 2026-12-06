@AGENTS.md

# Claude Code specifics

- The `ailab-engineering` plugin is active: guard hooks block forbidden
  operations deterministically. If a hook blocks you, do not reword the command
  to get around it; stop and ask the owner. Exceptions, retried as the message
  says without asking the owner: `SCRATCH_CLEANUP_REDIRECT` (through
  `scratch.sh clean-path`), `UNRESOLVED_DELETE_REDIRECT` (make the delete target
  visible) and `GIT_STAGE_REDIRECT` (stage through `wp-stage.sh`).
- Start implementation with `/ailab-engineering:work-package <ID> <goal>`,
  finish with `/ailab-engineering:wp-close`, end long sessions with
  `/ailab-engineering:handoff`.
- Review T2/T3 work with `/ailab-engineering:review` (the work-package skill does
  this): `spec-reviewer` and `reviewer` in parallel, `security-reviewer` for T3,
  bounded rounds, then `qa-runner` once. `qa-runner` also for test suites longer
  than a minute.
- Code intelligence: the `codeintel` skill and `${AILAB_PLUGIN_ROOT}/scripts/intel.sh`
  (impact, history, signals, arch-check); owner catch-up with
  `/ailab-engineering:change-intel`.
- Host or production verification: `/ailab-engineering:host-gate` writes a script
  for the owner to run; never run it against production yourself.
- Temporary files: use `${AILAB_PLUGIN_ROOT}/scripts/scratch.sh` for task-owned
  temporary files (`new <label>`). Prefer `clean-path <abs-path>...` over complex
  recursive Bash deletion. On `SCRATCH_CLEANUP_REDIRECT`, resolve the exact
  absolute path and retry through the helper without asking the owner. Never
  use scratch cleanup for project files, production, backups or evidence.
  The session's scratch and Claude Code's scratchpad are session-owned: create,
  change and delete there without asking the owner.
- Git inside an active work package: stage with `${AILAB_PLUGIN_ROOT}/scripts/wp-stage.sh`
  (validated against the WP scope; `--changed`, paths, or `--stdin` for a generated
  list) and commit locally; push, pull requests and merges need the owner's word.
- Prefer CLI tools (`git`, `gh`, `sqlite3 -readonly`, `docker ... --format`)
  over adding MCP servers. Read-only `gh` commands run freely; `gh` commands that
  publish or change remote state ask the owner.
