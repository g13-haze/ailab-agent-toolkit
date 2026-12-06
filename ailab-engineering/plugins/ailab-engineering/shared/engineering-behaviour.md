<!-- ailab:engineering-behaviour:start -->
## Engineering behaviour
- Think before coding: state assumptions and open questions. When two readings differ in cost or risk, name both and ask.
- Simplicity first: least code meeting acceptance criteria; no unrequested features, abstractions or impossible-case handling.
- Surgical changes: change only what the task needs, in existing style. Remove only what your change made unused; report unrelated problems instead of fixing them.
- Goal-driven execution: every step has a check that can fail (`step → verify: <command or observation>`), run before the next step. A bug fix starts with a reproducing test.
- Lean execution: one approved scope, no scope creep; parallelize independent checks; reuse valid evidence; stop once acceptance criteria are met. Never trade a security or quality gate for speed.
<!-- ailab:engineering-behaviour:end -->
