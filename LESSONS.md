# blood-code lessons

Blood-code-specific lessons learned. Read before starting work. Generic working principles live in pstack skills/memory (see the memory index at `~/.claude/projects/.../memory/MEMORY.md`); this file holds the blood-code instances and technical facts.

## Workflow

- **Delegate, don't drive.** The parent session orchestrates persona workers; it does not edit, commit, merge, or run gates inline. "Trivial edit / consistency check" is not a carve-out. See `[[delegate-to-subagents]]`.
- **Fresh pull before worktree/merge.** `git fetch origin` + `git merge --ff-only origin/main` on the base before any `git worktree add` or merge/rebase. Avoids stale-base bugs. See `[[fresh-pull-before-worktree]]`.
- **Push every verified commit; never strand verified work.** Standing guarantee: (1) fresh pull (`git fetch origin` + `git merge --ff-only origin/main`) before ANY worktree create or merge; (2) push every verified/complete commit to the remote at the earliest safe point (after verification + merge) — never leave verified work stranded unpushed; (3) in-progress work may stay local pending verification, but once verified it must be pushed. See `[[fresh-pull-before-worktree]]`.
- **Verify by reproduction, not trust.** Every phase gets independent verification (reproduce the gates) + formal review before it is "ready". The orchestrator does not run gates inline; it spawns a verifier/reviewer worker.
- **Worker claims are hypotheses.** Two false positives this session: a reviewer flagged `let tcs = tcs` as "dead code" (it is a required rebind — deleting it broke the build) and flagged a TLS-wiring redundancy (load-bearing). Reproduce every bug claim before acting on it. See `[[verify-by-reproduction]]`.

## Verification & testing

- **A test must fail when the logic breaks.** "39/39 pass" is not evidence of quality. A test is real only if it would FAIL when the logic breaks; coverage of error paths and value-dependent assertions is what counts. See `[[test-rigor-mutation-testing]]`.
- **Mutation testing is the proof.** Introduce a realistic defect, confirm the test fails, revert. This session's audit caught 11/12 mutations and found a real gap: `tool_read` swallowing a missing-file error, untested.
- **Fixture realism matters as much as assertion strength.** A fixture encoding a wrong wire shape "passes" but encodes the bug. Anthropic Messages streaming is FLAT (`delta: {type:"text_delta", text}` and `delta: {type:"input_json_delta", partial_json}`) — not nested wrappers. Fixtures must encode the real shape.

## Toolchain (macOS)

- **SDKROOT pin required to link.** Apple clang 17 can't parse the macOS 27 CLT SDK; set `SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk`. Also `PATH=$HOME/.blood/bin`. See `[[blood-toolchain-macos-quirks]]`.
- **pkg/http dep recipe.** `blood pkg add http` + `blood pkg lock`; grants in `workspace.blood` (`Grant { via: ["http","tls"], caps: [.Fs] }`). `http.Tls`/`http.HostLookup` have no default layer — provide `http.TlsNone` + `http.LiteralLookup` for plain-HTTP testing.

## Language / syntax (Blood 0.0.27)

- **`needs` before `fails`.**
- **No `let mut`.**
- **`.clone()` at view escapes.**
- **Named catch arms** (`std.json.Bad { .. }`), not catch-all `_`.
- **A `match` pattern binding mutated in place needs an explicit local rebind** (`let x = binding`) — that rebind is load-bearing, not dead code.
- **`std.sys.argv_command` nulls stdout** — use `std.sys.command` + `std.sys.arg` for subprocesses.

## Packages & architecture

- **`pkg/html` has no HTML parser** — webfetch uses a minimal tag stripper (deviation c), not a DOM parser.
- **Anthropic streaming wire format is flat** (see Verification above): `delta: {type:"text_delta", text}` / `delta: {type:"input_json_delta", partial_json}`. The plan's original snippet was wrong; fixed in commit 8060475.
- **`http.tls` is a separate package from `http`.** `http.tls.Live` transitively needs the `tls.Tls` service, provided by `tls.Unaudited` (the only pure-Blood layer) + `std.sys.TlsRoots.Live` for real cert verification. The audited `tls.openssl.Live` is Linux-only + C shim.
- **`http.tls` / `pkg/tls` is EARLY PRE-ALPHA and UNAUDITED** — a named security ceiling (see SECURITY.md).

## Security & secrets

- **Credentials never live in the repo.** The NVIDIA API key is at `~/.blood-code/nvidia_api_key` (chmod 600, outside the repo).

## Commit conventions

- **No `Co-Authored-By` / AI-attribution trailer.** Hard user requirement; 46 occurrences were stripped from PLAN.md. See `[[blood-code-commit-no-trailer]]`.

## Garden rules

- **No comments in any `.blood` source file** (garden rule 5). Ceilings go in PLAN.md's Ceiling Ledger with `ponytail:` markers.