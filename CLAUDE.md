# blood-code project memory

blood-code is a terminal coding agent written in Blood 0.0.27. This file is the normative project memory loaded into the system prompt by `agent.load_project_context`. It describes the build route, workflow, invariants, and finish/PR gate. `AGENTS.md` re-exports it via `@CLAUDE.md`.

## Build route

Toolchain: Blood 0.0.27. Environment (mandatory):

```
export PATH="$HOME/.blood/bin:$PATH"
export SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk
```

Gate command (run after every change):

```
blood check --all-errors && blood lint && make check-comments && make check-hygiene && BLOOD_NO_VERDICT_CACHE=1 blood test && blood build blood_code.main -o target/blood-code && blood build perf.main -o target/perf && blood build light.main -o target/perf_light && python3 -I perf/measure.py
```

## Module structure

Code lives only in `agent/`, `blood-code/`, `perf/`, `docs/`. No stray root code folders. `CLAUDE.md` and `AGENTS.md` at the repo root are intended project memory, like `README.md`.

- `agent/` — core library: loop, tools, providers, MCP, sessions, permissions, context, compact.
- `blood-code/` — CLI app and TUI renderer (`blood-code/render/tui.blood`).
- `perf/` and `perf/light/` — performance harnesses.
- `docs/` — PLAN.md, SPEC.md, STRUCTURE.md, LESSONS.md.

## Workflow

- Work in isolated git worktrees on feature branches; never commit directly to `main`.
- Fresh pull before any worktree/merge: `git fetch origin && git merge --ff-only origin/main`.
- Push every verified commit; never strand verified work.
- Tests first (TDD): write the failing test, confirm it fails, implement, confirm pass, then mutation-prove (introduce defect, confirm fail, revert, confirm green).
- Use `BLOOD_NO_VERDICT_CACHE=1 blood test` to force uncached runs.

## Invariants (never violate)

- No comments in any `.blood` file (garden rule 5). Verify with `grep -rnE '^\s*(//|#)'` on changed `.blood` files.
- No `Co-Authored-By` / AI-attribution trailer in commit messages.
- No API keys or credentials in any file, commit, test fixture, or output.
- No `let mut` — `let` is reassignable; pass `mut x` to functions.
- No trailing semicolons. `pub`/`priv` on every item and field.
- No `+` on `str` — use `std.text.push` / `std.text.join`.
- Numeric literals carry suffix: `0u64`.
- Linear structs (e.g. `McpPool`) consumed exactly once on every exit path.
- Tests take no `needs` clause — supply layers via `provide { ... }`.
- View escapes need `.clone()`.

## Finish / PR gate

Before declaring a change complete:

1. `blood check --all-errors` passes.
2. `blood lint` passes.
3. `BLOOD_NO_VERDICT_CACHE=1 blood test` passes (mutation-proven for new logic).
4. `make check-comments` passes (no `//` or `#` lines in `.blood`).
5. `blood build blood_code.main -o target/blood-code`, `blood build perf.main -o target/perf`, `blood build light.main -o target/perf_light` succeed.
6. `python3 -I perf/measure.py` passes.
7. No orphan processes: `ps aux | grep target/blood-code | grep -v grep` empty.
8. Comment scan empty on changed `.blood` files.
9. Commit without AI-attribution trailer, push the branch.

@docs/STRUCTURE.md
@docs/LESSONS.md