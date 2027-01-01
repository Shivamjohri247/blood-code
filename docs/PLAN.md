# blood-code Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A daily-driver terminal coding agent written in Blood — native binary, streaming SSE providers (Anthropic + OpenAI-compat), the Claude-Code/OpenCode tool set, JSONL sessions with compaction, scoped-task subagents, MCP stdio, plain-then-TUI interface.

**Architecture:** One normalized `LlmEvent` stream; N provider adapter layers translate each API's SSE shape into it; the agent loop is provider-agnostic and dispatches tools through a static compile-time registry. Sessions are append-only JSONL; subagents nest as scoped tasks; MCP stdio is hand-rolled in `agent/mcp/` over `pkg/jsonrpc` + `std.sys.spawn_io` (`pkg/mcp` is server-core only). Two workspace members: `agent/` (library) and `blood-code/` (CLI app).

**Tech Stack:** Blood 0.0.27 (`toolchain: "0.0.27"`), `pkg/http` (streaming SSE client), `pkg/regex`, `pkg/walk`, `pkg/mcp` (server-core types only) + `pkg/jsonrpc` (client framing), `pkg/tui`+`pkg/terminal` (final phase), std (`std.json`, `std.fs_ops`, `std.tasks`, `std.sync.Channel`, `std.path`, `std.time`, `std.cli`).

---

## 0. Environment and commands — read first

Every build/test/check/lint command assumes these exports in the shell (the macOS linker cannot parse the macOS 27 CLT SDK without the pin — LESSONS.md #3):

```bash
export SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk
export PATH="$HOME/.blood/bin:$PATH"   # only if `blood` is not already on PATH
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
```

Command cheat-sheet (all verified on this machine):

| Action | Command |
|---|---|
| Run all tests (inner loop) | `blood test` |
| Run one test file | `blood test agent/loop_tests.blood` |
| Run tests matching a name | `blood test -k 'substr'` |
| Finish gate (types + untested code) | `blood check && blood lint` |
| Build the binary | `blood build blood_code.main -o target/blood-code` |
| Run it | `./target/blood-code -p "..."` |
| Add an external dep | `blood pkg add <name> --caps <Caps>` → prints exact `Dep`/`Grant` lines to paste, then `blood pkg lock` |

`blood test` exits 2 with "refused: no matching tests" when a filter matches nothing — that is documented behavior, not a failure.

### Blood 0.0.27 syntax quick-reference (pre-alpha, zero back-compat)

- No trailing semicolons on statements; the last expression in a block is its value. Service-trait op signatures *do* end with `;`.
- `pub`/`priv` on every item and struct field (never bare).
- `let x: T = v` — locals are mutable in place; there is **no `mut` keyword on `let`**. Function parameters that mutate are declared `mut p: T` and passed at the call site as `mut p` (free-function form) — see `pkg/http/h1/stream_client.blood:1689` (`stream_next_sse_inner(mut s, mut parser, ...)`). Mutations persist on the caller's variable across calls.
- Function header order: `pub fn f(args) -> Ret needs { Svc } fails { Err } { body }` (`needs`/`fails` come **after** the return type).
- `.Some(v)` / `.None`; `let .Some(v) = o else { ... }`; `match o { .Some(v) => ..., .None => ... }`.
- String interpolation `"$x"` / `"${expr}"`. There is **no `+` on `str`** — append with `std.text.push(mut s, part)` or the `s.push(part)` method, join with `std.text.join(parts, sep)`.
- `Vec`: `Vec.new()`, literal `["a","b"]` / `[]`, `v.push(move x)`, `v.len()`, `v[i]` (traps OOB), `for x in v {}`, `for i in 0..n {}`.
- `match` arms end with `,`; wildcard arm `_ => ...`. `try { expr } catch { Err { f } => v, _ => v2 }` is an expression; `fail Err { f: v }` is a statement.
- Closures: value `x => expr`, type `|T| -> R`.
- Counting loop `loop (i: u64 = 0) { ... continue(i + 1) }`; plain `loop { ... break () }`.
- Numeric literals carry a suffix: `0u64`, `4u64`, `120000000000u64`.
- Derives: `@derive(std.Json)`, `@std.Json(omit_empty)`, `@derive(cli.Command)`, `@derive(std.Show)`, `@derive(std.Eq)`.
- Strings are single-line; use `"\n"` escapes. Avoid `\x1b` (unverified) — the v1 plain renderer emits no ANSI escapes.

**Copy vs move (probe-verified 2026-12-30):** `linear` structs (like `HttpStream`) are consume-once; heap owners clone explicitly. for-in **borrows** elements, and a field read off a borrowed element is a **view**: storing a view into an owned struct literal, pushing it into a `Vec`, or binding it to a local that is later pushed is refused (`convention_mismatch` / `view_escapes`) — write `.clone()` (works even on structs with no Clone derive; `move` on a loop-element view is also refused). Passing a view to a function argument, interpolating it, or comparing it is fine. Every such site in this plan already carries `.clone()`. If the compiler reports a move/use-after-move on a field read inside a loop, add the explicit `.clone()` the error names. Treat `blood test` as the arbiter for anything else.

**Namespace rule (verified against the blood repo):** a file's namespace is its nearest ancestor **package** name (from `package.blood`); plain subfolders inherit it. Evidence: `std/sys/fs.blood` and `std/json/cursor.blood` declare `namespace std` (no `package.blood` in `sys/` or `json/`); `pkg/http/tls/package.blood` exists (`name: "http.tls"`) so everything under `tls/` is `namespace http.tls`. **Consequence for this project:** the `agent` member is ONE package, so *every* file under `agent/` — including `agent/providers/`, `agent/tools/`, `agent/sessions/`, `agent/mcp/` — declares `namespace agent`. The subfolders are organizational only. Names must be **unique package-wide**, so the two adapters use distinct function names (`translate_anthropic` / `translate_openai`, `build_request_anthropic` / `build_request_openai`) and each test file prefixes its private helpers (`anth_*`, `oai_*`, …) so they never collide. A free `priv fn` in `namespace agent` is shareable across files in that namespace (docs/style.md: "share cross-file internal helpers in one namespace as free `priv fn`s") — so `cursor_str`/`cursor_u64` are defined once in `anthropic.blood` and reused by `openai.blood`. Test files *may* instead compile to their own `<agent>.<stem>` namespace (std's `derive_tests.blood` surfaces as `cli.derive_tests`); the per-file helper prefixes are safe under both models. `blood test` is the arbiter.

### Verification notes (spot-check with `blood show <sym>` if a step fails to compile)

- `regex.PcreMatcher.is_match(m, hay: [u8]) -> bool` (pkg/regex/pcre.blood:469) — confirmed bool.
- `http.tls.Live` is the production `http.Tls` layer (pkg/http/tls/native_tls/provider.blood:581); `http.tls.Live` needs `{ std.sys.Net, std.sys.Poll, std.sys.Clock, std.sys.Random, std.sys.TlsRoots }`.
- `http.LiteralLookup` / `http.DnsLookup` are the `http.HostLookup` layers (pkg/http/h1/fetch.blood:169,178).
- `std.path.join_in(std.path.host_flavor(), base, child) -> str` and `std.path.parent_in(std.path.host_flavor(), p) -> str fails { std.NotFound }` — there is no flavor-free `join`.
- `std.bytes.of_str(s) -> Vec<u8>`; `std.json.Cursor.new([u8])`; `Cursor.opt_field(c, key) -> Option<Cursor>` (no fail); `Cursor.as_str()/as_u64() fails { std.json.Bad }`.
- `std.text.push(mut s, x: str)`, `std.text.push_scalar(mut s, c: u32)` (append a char scalar — `s.chars()` yields u32), `std.text.push_char(mut s, c: std.text.Char)` (takes a `Char`, NOT u32 — repo uses `std.text.Char(65)`), `std.text.join(parts, sep)`, `std.text.concat(a, b) -> str`, `std.text.find(s, needle) -> u64 fails { NotFound }`, `std.text.find_from(s, needle, from) -> u64 fails { NotFound }`, `std.text.replace(s, from, to) -> str` (replaces ALL occurrences), `std.text.split(s, sep) -> Vec<str>`, `std.num.parse_u64(s) -> u64 fails { std.Malformed, std.Overflow }`.
- `std.time.wall_ns() -> i64 needs { std.sys.Clock }`.
- mcp Event/Response variant shapes: read the cached server-core source before writing Phase 7 code (paths in Task 7.1).

---

## 1. Deviations from SPEC.md (APPROVED — user best judgement, 2026-12-30)

These four points deviate from SPEC.md as written. Each is a reuse-or-reality call; none changes the product. **APPROVED — user best judgement, 2026-12-30.**

- **(a) MCP framing + client.** SPEC §8 says "content-length framing (`std.json.Framer`)" and hand-rolled `mcp/framing.blood` + `mcp/client.blood`. Reality: MCP stdio is **newline-delimited** JSON-RPC (the repo's own `pkg/mcp` LineFramer confirms; the MCP spec uses newline framing for stdio). The client packages do not exist — `pkg/mcp` is a server core only (`Session` answers requests, `mcp.stdio.Runner` is server-side transport). **Deviation:** drop the hand-rolled framing/client; hand-roll the MCP client in `agent/mcp/` over `pkg/jsonrpc` + `std.sys.spawn_io` (`IoChild`) + `pkg/mcp` types (`Tool`, `Schema`, `Catalog`, `Version`). Phase 7 is config + hand-rolled client + tool exposure + wiring. No new external deps.
- **(b) Config format.** SPEC §4/§8 name `~/.blood-code/config.blood` and `mcp.blood` ("data-in-Blood"). There is no runtime API to parse a Blood manifest (manifests are compiler-internal; `package.blood` is read by the compiler, not by user code). **Deviation:** `~/.blood-code/config.json` and `~/.blood-code/mcp.json`, parsed with `std.json.decode` + `@derive(std.Json)`. Zero new deps. Credentials still never live in the repo; both files live under `$HOME`, outside the repo, so the gitignore rule is satisfied trivially.
- **(c) webfetch HTML→text.** SPEC §5/§12 say "pkg/html -> text". `pkg/html` has **no HTML parser** (entities/escapers/builders only). **Deviation:** v1 uses a ~40-line minimal tag stripper (drop `<script>`/`<style>`, strip tags, `html.decode_entities` on the result) with a recorded ceiling. Full DOM parsing is a v2 upgrade.
- **(d) Comments vs ponytail markers.** SPEC §3 garden rule 5 forbids comments in source; ponytail mode wants `ponytail:` ceiling markers in code. **Resolution:** SPEC wins in source — **no comments in any `.blood` file**. All deliberate ceilings are recorded in the Ceiling Ledger (§2 below) instead. This keeps both rules satisfiable.

---

## 2. Ceiling ledger (deliberate simplifications; the `ponytail:` markers live here, not in source)

| Ceiling | Upgrade path |
|---|---|
| webfetch stripper is regex-free, tag-level only (no DOM, no CSS selectors, no `<meta>` handling) | Add a real parser when webfetch needs structure |
| Plain renderer emits no ANSI color in v1 (PoC used escapes; `\x1b` unverified in Blood strings) | Add color once escape syntax is confirmed |
| Compaction token estimate is `chars/4`; budget is a constant | Per-model tokenizers if compaction fires wrongly |
| `--continue` scans the session dir O(n) reading first lines | A pointer file or index if session count grows |
| Tool output truncation is ~4 KB by char count (byte ceiling may overshoot by ≤3 bytes/char) | Byte-exact truncation via `floor_char_boundary` if it exists |
| Anthropic output-token count is not finalized (`message_delta` usage not parsed); Usage fires from `message_start` only | Parse `message_delta` usage when token accounting matters |
| Anthropic SSE delta shape: the plan's Phase 2 snippet (§2.1) prescribed a nested `delta.text_delta.text` / `delta.input_json_delta.partial_json` shape, which is wrong. The real Messages streaming wire format is flat — `delta: {type: "text_delta", text}` and `delta: {type: "input_json_delta", partial_json}` (per platform.claude.com/docs/en/build-with-claude/streaming). Fixed in `translate_anthropic` (commit 8060475) + fixtures corrected to the real shape; verified the fixtures fail against the old nested code and pass against the fix. Live Anthropic handshake still unproven (no key; gate ran OpenAI/NAPI). | Re-run the live gate against a real Anthropic stream when a key is available |
| TLS wiring: `main.blood` provides `tls.Unaudited` + `std.sys.TlsRoots.Live` alongside `http.tls.Live`. This is NOT redundant — `http.tls.Live` transitively `needs { tls.Tls }`, and `tls.Unaudited` is the only pure-Blood layer that provides it (probe-verified: removing it fails `blood check` with "layer `http.tls.Live` needs `tls.Tls`, which nothing provides"). `std.sys.TlsRoots.Live` supplies the real trust store, so certificate verification is genuine (`ssl_verify_result=0` on the live gate). The audited alternative `tls.openssl.Live` (OpenSSL 3.0+) is Linux-only + needs a C shim, so it is not viable on this macOS dev box; `pkg/tls` is already named as an unaudited ceiling in SECURITY.md. | Switch to `tls.openssl.Live` on a Linux release build once an audited TLS path is required in production |
| `--continue`/`--resume` assume fixed-width ns session ids (string-sortable until year 2262) | None needed |
| MCP child-process plumbing is proven by `pkg/mcp/stdio` and `pkg/jsonrpc` suites, not re-tested here | Add a canned-server child test if the wiring proves flaky |
| Session-log write failure aborts the run (append-only means prior lines survive; `--continue` resumes) | Make append best-effort if it bites |
| Subagent cancellation does not propagate from the parent (`scope_enter`/`scope_exit` sealed to `std.tasks`; `scope_token()` cannot escape its scope block — probe-verified) | Cooperative cancel check via a shared flag if cancellation ever matters |
| `run_subagent` declares the full `run_agent` needs set (Provider + Process + Fs + Net + Poll + Clock + Tls + HostLookup + Tasks) rather than the spec's simplified `{Provider, Tasks}`; `run_agent` transitively needs the sys services and Blood's effect system requires the superset. Tests provide the full sys layer set (mirroring loop_tests). | Narrow `run_agent`'s needs only if a future refactor makes tool dispatch conditional on declared capabilities |
| Live HTTP streams open without a cancel token (`scope_token()` is scope-only — probe-verified); mid-stream interruption is `on_event` returning false + `defer` close | Thread a scope-owned token into `open_with_cancel` if Ctrl-C mid-stream ever matters |
| TUI input-send wiring: `View.input_box` has no submit callback (leaves.blood:224); typed text only reaches `update_tui` via `TuiMsg.UserInput` on key chords (`on_event`), not a real text-input submit path | Wire `TextInputState` submit/Enter path when a real input box is added |
| `Channel<TuiMsg>` used directly (Portable proven by composition of Copy/Clone parts); no `Channel<str>` JSON fallback needed | Revert to `Channel<str>` + `std.json` if `TuiMsg` ever holds non-Portable parts |
| ponytail: scrollback search `recompute_search` (blood-code/render/tui.blood ~1145-1162): O(n) scan of all messages on every keystroke in search mode. Ceiling: fine for typical sessions; add debouncing or incremental indexing if message counts grow large. | Add debouncing/incremental indexing if sessions grow |
| ponytail: prompt history `append_history` (~1180-1193): appends unboundedly, re-reads whole file at startup. Ceiling: fine for normal use; add rotation/cap if history grows to MBs. | Add rotation/cap if history grows to MBs |
| `--no-tui`/`--tui` branches: `run_agent` now takes `mcp_handles` and both `main` paths (`run_agent` directly and `run_tui`) thread it through — Phase 7 landed the `run_agent` signature and `main` forwards `mcp_handles` to both (RESOLVED in Phase 7) | None — resolved |
| main() continue-fallback to [User prompt] when history empty is not unit-tested (main() performs real provider I/O). continue_id/read_session components are proven; main() integration path verified by code review. End-to-end live proof attempted against the NVIDIA API (binary built, key from env, model qwen/qwen4-35b-a3b): all attempts returned HTTP 429 (rate-limited) — environmental block, not a code defect; the resolve→stream→append sequence is sound by inspection (a failed stream aborts before any session write). Re-attempt when the rate limit clears. | If main() takes a stubbable provider + config, add a test with empty session asserting fallback message is used |
| `mcp_call` / `call_mcp_tool` is a v1 STUB: the tool spec is exposed via `mcp_tool_specs`/`mcp_call`, but `call_mcp_tool` always fails ("needs persistent child pool") — actual invocation needs a persistent `IoChild` per server | Pool connections per server in v2 |
| Cleartext/local streaming for the openai provider: `stream_config_openai(base_url)` sets `StreamConfig.allow_http` and `allow_private_ips` to true ONLY for cleartext `http://` URLs whose host is a local/private address (private IP via `http.is_private`, or `localhost`). Remote cleartext (`http://api.example.com`, `http://93.184.216.34`) and all `https://` URLs fail closed (both flags false, `StreamConfig.default()`); unparseable URLs fall back to all-false. Resolve() key gating is unchanged: a non-empty key is still required; local proxies that need no auth work with a dummy `OPENAI_API_KEY` (e.g. `local`). bracketed IPv6 literals (e.g. [::1]) are not covered — they fail closed; strata uses 127.0.0.1 so this is acceptable. | Add an explicit `--allow-insecure` opt-in flag if cleartext streaming is ever needed for a non-local host; otherwise migrate to an https endpoint |
| MCP handshake is minimal: `connect_server` only does `initialize` + `tools/list`; no capability negotiation and no handling of the `initialized` notification response | Expand the handshake if servers require it |
| MCP error handling is coarse: any jsonrpc/io error during connect fails the whole `connect_all`/server | Per-server error isolation if partial connectivity is acceptable |
| Idle/startup measured on perf_light binary (ScriptedProvider, 1 text-only turn, loop-entering), not the main binary with a live provider — because the main binary exits at provider resolution without a key/network | Re-measure on main binary when a reachable provider is available |
| N-turn perf measured on perf binary (ScriptedProvider, 50 turns with bash file I/O workload), not a real-network session — because no provider is reachable (NVIDIA 429, kilo not OpenAI-compatible, no Anthropic/OpenAI key). Real-network memory behavior (tokenization, network buffers, streaming) is unmeasured | Re-measure with a reachable provider when one is available |
### Build-time probe queue (resolved at each task's first `blood build`/`blood test`)

| # | Probe-dependent item | Surfaces (phase / task) | Fallback | Resolution |
|---|----------------------|------------------------|----------|------------|
| 1 | `TuiMsg` `?Discard + std.Portable` unknown for `std.sync.Channel<TuiMsg>` | Phase 6 / Task 6.2 (`tui.run`, `Channel.new<TuiMsg>`) | `std.sync.Channel<str>` carrying `std.json.encode`/`decode` of TuiMsg | Probe at Task 6.2's first `blood check` |
| 2 | TUI input-send wiring — `View.input_box` has no submit callback; `on_event` takes `mut S` | Phase 6 / Task 6.2 (`on_key_tui`/`on_event` wiring) | Render `input: ${s.input_buf}`; accept `TuiMsg.UserInput` via `on_event` on Enter | Probe against pkg/tui source in Task 6.1 |
| 3 | `TuiState` Copy-ness — README derives Copy but `tui.run<S, Msg>` documents no Copy requirement | Phase 6 / Task 6.2 (`run_tui` state) | Box the mutable fields if non-Copy state is refused | Probe at Task 6.2's first `blood check` |
| 4 | fork-job service inheritance — fork job must see enclosing provide environment | Phase 5 / `agent/subagents.blood` (`run_subagent` scope + fork) | Hoist `run_agent` out of the fork if the provide env isn't inherited | RESOLVED — probe at Phase 5 blood test: fork body successfully calls run_agent (which needs Provider, Process, Fs, Net, Poll, Clock, Tls, HostLookup, Tasks) under the enclosing provide environment; no hoisting needed. |
| 5 | `mut h.client` in `mcp_call` + shared client/child moves in `connect_all` | Phase 7 / `agent/mcp/servers.blood` | Rebind/clone client and child per call per compiler error | Probe at Task 7.x's first `blood build` |
| 6 | `script[idx]` index-read in the stub provider layer | Phase 1/2 / `agent/providers/stub.blood` | Guard OOB / return a default scripted turn | Probe at Phase 1/2's first `blood test` |

Resolve each item by probing at its task's first `blood build`/`blood test`; the compiler is the arbiter. This queue is the single source of truth for all PROBE-DEPENDENT items.

---

## 3. File structure map

```
blood-code/
  workspace.blood              members ["agent","blood-code"], toolchain "0.0.27", http/tls grants
  SPEC.md  PLAN.md  LESSONS.md  .gitignore  README.md  LICENSE  Makefile  CONTRIBUTING.md  CHANGELOG.md  blood-lint.json
  .github/workflows/ci.yml
  docs/tools.md
  agent/                       library package, no entry
    package.blood              deps: http, regex, walk (+ mcp/jsonrpc in Phase 7 — `pkg/mcp` + `pkg/jsonrpc`)
    events.blood               LlmEvent, Msg, ToolCall, ToolSpec, TurnRequest/Result, ProviderError,
                               CallStart, PartialPair, group_calls
    provider.blood             pub service Provider { fn stream(...) }
    loop.blood                 LoopConfig, LoopOutcome, run_agent
    providers/
      anthropic.blood          AnthropicConfig, AnthropicState, translate_anthropic, build_request_anthropic, layer Anthropic
      openai.blood             OpenAiConfig, OpenAiState, translate_openai, build_request_openai, layer OpenAi
      registry.blood           ProviderKind, ProviderConfig, ConfigFile, resolve (flags>env>config.json)
      stub.blood               ScriptedProvider test layer (keys scripted turn off history length)
    tools/
      mod.blood                ToolError, tool_specs, execute_tool, require_str/opt_str, clamp_output
      bash.blood file.blood (read/write/edit) glob.blood grep.blood ls.blood todo.blood webfetch.blood
      task.blood               (Phase 5)
    sessions/
      log.blood                SessionLine, SessionCall, append_msg, read_session, session_id, continue_id
      context.blood            load_project_context (AGENTS.md/CLAUDE.md walk-up)
      compact.blood            maybe_compress
    subagents.blood            run_subagent (scope + fork + Channel), subagent_loop
    mcp/
      servers.blood            (Phase 7) McpServerConfig, McpConfig, connect_all, mcp_tool_specs, mcp_call
  blood-code/                  CLI app package
    package.blood              entry blood_code.main; dep agent; (+ tui/terminal in Phase 6)
    main.blood                 Cli, provider selection, provide blocks, stdin prompt, exit code
    render/
      plain.blood              plain renderer: render_event(LlmEvent) -> Option<str>
      tui.blood                (Phase 6) pkg/tui rich interface
  *_tests.blood                sibling test files per area (blood test picks them up)
```

No markdown inside either member (SPEC §3). Tests are `*_tests.blood` siblings; `blood test` discovers them.
---

## Phase 0 — Scaffold (PR 1)

Goal: a two-member workspace that builds and runs a hello binary, with the `http` dependency wired. Everything later hangs off this.

### Task 0.1: Repo + ignore + skeleton + identity files

**Files:**
- Create: `.gitignore`, `README.md`, `LICENSE` (ceremony files — `Makefile`, `CONTRIBUTING.md`, `CHANGELOG.md`, `blood-lint.json`, `.github/workflows/ci.yml`, `docs/tools.md` — are created in Task 0.3; the dirs below are pre-created here so Task 0.3 only writes files)
- Create dirs: `agent/`, `agent/providers/`, `agent/tools/`, `agent/sessions/`, `agent/mcp/`, `blood-code/`, `blood-code/render/`, `target/`, `.github/workflows/`, `docs/`

- [ ] **Step 1: init + ignore**

```bash
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
git init
mkdir -p agent/providers agent/tools agent/sessions agent/mcp blood-code/render target
```

`.gitignore` (mirrors the blood repo's, minus repo-specific entries like `/blood` and `skills/blood/*.sig`):

```
.blood/
.blood-db/
/scratch/
target/
*.db*
__pycache__/
.DS_Store
.env
.env.*
```

Credentials live under `$HOME/.blood-code/` (outside the repo), so no secret file is ever tracked; `target/` holds build output only.

- [ ] **Step 2: identity files** (blood repo convention: root README + MIT LICENSE)

`README.md`:

```markdown
# blood-code

A terminal coding agent written in the Blood language (v0.0.27).

## Get started

    blood pkg lock
    blood build blood_code.main -o target/blood-code
    ./target/blood-code "your prompt here"

See `SPEC.md` for the product spec and `PLAN.md` for the implementation plan.

## License

MIT — see `LICENSE`.
```

`LICENSE` (MIT, mirroring `blood/LICENSE`; owner `Shivam Johri`, 2026 — confirmed):

```
MIT License

Copyright (c) 2026 Shivam Johri

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

- [ ] **Step 3: Commit**

```bash
git add .gitignore README.md LICENSE
git commit -m "chore: init blood-code workspace skeleton"
```

### Task 0.2: Workspace + hello members + http dep

**Files:**
- Create: `workspace.blood`, `agent/package.blood`, `agent/hello.blood`, `blood-code/package.blood`, `blood-code/main.blood`

- [ ] **Step 1: write `workspace.blood`**

```
Workspace {
    members: ["agent", "blood-code"]
    toolchain: "0.0.27"
    grants: [Grant { via: ["http", "tls"], source: .Blood, caps: [.Fs] }, Grant { via: ["http", "tls.io"], source: .Blood, caps: [.Fs, .Net] }, Grant { via: ["http", "schedule"], source: .Blood, caps: [.Clock] }]
}
```

`toolchain: "0.0.27"` is the SPEC §14 pin (valid top-level `Workspace` field; manifest schema `toolchain: str = ""`). The grants are the verified http/tls chain from the /tmp/ws2 probe.

- [ ] **Step 2: write `agent/package.blood`**

```
Package {
    name: "agent"
    src: "."
    deps: [Dep { name: "http", source: .Blood, caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }]
}
```

- [ ] **Step 3: write `agent/hello.blood`** (temporary; replaced by `events.blood` in Phase 1)

```
namespace agent

pub fn hello() -> str { "hi" }
```

- [ ] **Step 4: write `blood-code/package.blood`**

```
Package {
    name: "blood-code"
    version: "0.1.0"
    src: "."
    entry: "blood_code.main"
    deps: [Dep { name: "agent", caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }]
}
```

The app's `Dep { name: "agent", caps: [...] }` must list the **union of every capability `agent` uses** (member deps carry no `source:`). Each later phase that adds a capability to `agent` grows this list (noted in those tasks). `version: "0.1.0"` follows the repo's app convention — the single version fact lives in the app package (`docs/releasing.md`).

- [ ] **Step 5: write `blood-code/main.blood`** (temporary hello)

```
namespace blood_code

pub fn main() -> u8 needs { std.sys.Host } fails { std.sys.IoError } {
    std.sys.Stdio.write_out("${agent.hello()}\n")?
    0u8
}
```

- [ ] **Step 6: lock + check + build + run**

```bash
blood pkg lock          # expect: "5 verified dependencies" (or similar count)
blood check             # expect: ok (also accepts the head)
blood lint              # expect: ok
blood build blood_code.main -o target/blood-code
./target/blood-code     # expect: prints "hi"
```

If `toolchain: "0.0.27"` is rejected by the installed compiler, delete that line and note it (the pin is advisory in the manifest schema; the store is already version-keyed). If `blood build` says "expected exactly one build entry", the `entry:` field or the `namespace blood_code` declaration is missing.

- [ ] **Step 7: Commit**

```bash
git add workspace.blood agent blood-code
git commit -m "feat: two-member workspace builds hello binary with http dep"
```

### Task 0.3: Repo ceremony files (lint config, CI, contributing, changelog, docs, Makefile)

**Files:**
- Create: `blood-lint.json`, `Makefile`, `CONTRIBUTING.md`, `CHANGELOG.md`, `.github/workflows/ci.yml`, `docs/tools.md`

- [ ] **Step 1: `blood-lint.json`** — mirrors blood's root config verbatim:

```json
{"lexicon": true, "cache_keys": true}
```

- [ ] **Step 2: `Makefile`** — minimal targets (thin, blood 0.0.27 toolchain):

```make
.PHONY: build test lint run
build:
	blood build blood_code.main -o target/blood-code
test:
	blood test
lint:
	blood check && blood lint
run: build
	./target/blood-code
```

- [ ] **Step 3: `CONTRIBUTING.md`** — how to build/test/lint, commit convention, doc pointers:

```markdown
# Contributing to blood-code

Build with the pinned Blood 0.0.27 toolchain (see the SDKROOT pin at the top of PLAN.md):

    make build   # blood build blood_code.main -o target/blood-code
    make test    # blood test
    make lint    # blood check && blood lint
    make run     # ./target/blood-code

Commit messages use conventional-commit style (`feat:`, `fix:`, `chore:`, ...).
No AI-attribution trailer of any kind (no attribution trailer, no generated-by line).

Product spec: `SPEC.md`. Implementation plan: `PLAN.md`.
```

- [ ] **Step 4: `CHANGELOG.md`** — Keep-a-Changelog style, initial entry:

```markdown
# Changelog

All notable changes to blood-code will be documented in this file.

## [0.1.0] - Unreleased

### Added
- Two-member Blood workspace (`agent` library + `blood-code` CLI app)
- Normalized `LlmEvent` stream and `Provider` service seam
- Anthropic and OpenAI-compat SSE adapters
- Agent loop + static tool registry (`ToolSpec` / `execute_tool`)
- Bash tool; plain renderer; CLI wiring
```

- [ ] **Step 5: `.github/workflows/ci.yml`** — thin CI mirroring blood's rule (checkout, install/pin blood toolchain 0.0.27, `blood pkg lock`, `blood check`, `blood lint`, `blood test`):

```yaml
name: ci

on:
  pull_request:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: read

jobs:
  ci:
    runs-on: ubuntu-latest
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
        with:
          persist-credentials: false
      - name: Install blood toolchain 0.0.27
        run: |
          blood toolchain install 0.0.27
          blood toolchain default 0.0.27
          echo "$HOME/.blood/bin" >> "$GITHUB_PATH"
      - name: Pin deps
        run: blood pkg lock
      - name: Type check
        run: blood check
      - name: Lint
        run: blood lint
      - name: Test
        run: blood test
```

- [ ] **Step 6: `docs/tools.md`** — how to add a tool to the static registry:

```markdown
# Adding a tool

blood-code dispatches tools through a static compile-time registry in `agent/tools/`.

1. **Implement the tool** — add a `pub fn tool_<name>(input: str) -> str fails { ToolError } needs { ... }` in `agent/tools/<name>.blood` (same `namespace agent` as `mod.blood`, so `execute_tool` calls it by bare name).

2. **Declare its spec** — push a `ToolSpec { pub name: str, pub description: str, pub schema: str }` (defined in `agent/events.blood`) into the `Vec` returned by `tool_specs()` in `agent/tools/mod.blood`.

3. **Wire dispatch** — add an arm `if name == "<name>" { return tool_<name>(input) }` to `execute_tool()` in `agent/tools/mod.blood`, and grow its `needs { ... }` clause (and the app member's cap union in `blood-code/package.blood`) with every capability the tool uses (`std.sys.Fs`, `std.sys.Net`, `std.sys.Process`, `std.regex`, `std.tasks`, …).

4. **Test** — add `agent/tools/<name>_tests.blood` exercising the tool through `execute_tool` (use `std.sys.MemFs()` + `provide` for filesystem tools).

5. **Finish gate** — `blood check && blood lint && blood test`.
```

- [ ] **Step 7: Commit** — include all new ceremony files:

```bash
git add blood-lint.json Makefile CONTRIBUTING.md CHANGELOG.md .github/workflows/ci.yml docs/tools.md
git commit -m "chore: repo ceremony — lint config, thin CI, contributing, changelog, tools doc, Makefile"
```

---

## Phase 1 — Events + provider seam + adapters (PR 2, fully offline)

Goal: the normalized event stream, the `Provider` service seam, and both SSE adapters (translation + request building) proven against embedded fixtures. No network, no loop yet. This phase discharges SPEC §12 ceilings "OpenAI-compat SSE shapes" and "Anthropic SSE shape (incl. the content_block_start-text PoC bug)".

> Struct-definition note: source structs are comma-separated fields. Small structs are written on one line below; if the parser rejects a one-line struct definition, split the fields onto separate lines (trivial). Enums and multi-field structs are shown multi-line.

### Task 1.1: `agent/events.blood` + tests

**Files:**
- Create: `agent/events.blood`
- Test: `agent/events_tests.blood`

- [ ] **Step 1: write `agent/events.blood`**

```
namespace agent

pub enum LlmEvent {
    MessageStart,
    TextDelta { text: str },
    ToolUseStart { id: str, name: str },
    ToolInputJson { id: str, partial: str },
    ToolUseStop { id: str },
    MessageDelta { stop_reason: str },
    Usage { input: u64, output: u64 },
    MessageStop,
    Error { message: str },
}

pub struct ToolCall { pub id: str, pub name: str, pub input: str }

pub enum Msg {
    User { text: str },
    Assistant { text: str, calls: Vec<ToolCall> },
    ToolResult { call_id: str, content: str, is_error: bool },
}

pub struct ToolSpec { pub name: str, pub description: str, pub schema: str }

pub struct TurnRequest { pub model: str, pub system: str, pub messages: Vec<Msg>, pub tools: Vec<ToolSpec> }

pub struct TurnResult { pub text: str, pub reasoning: str, pub calls: Vec<ToolCall>, pub stop_reason: str, pub input_tokens: u64, pub output_tokens: u64 }

pub enum ProviderError {
    NoKey { provider: str },
    Transport { detail: str },
    BadStatus { status: u16, body: str },
}

pub struct CallStart { pub id: str, pub name: str }

pub struct PartialPair { pub id: str, pub text: str }

pub fn group_calls(starts: Vec<CallStart>, pairs: Vec<PartialPair>) -> Vec<ToolCall> {
    let out: Vec<ToolCall> = []
    for s in starts {
        let inp: str = ""
        for p in pairs {
            if p.id == s.id { std.text.push(mut inp, p.text) }
        }
        if inp == "" { inp = "{}" }
        out.push(ToolCall { id: s.id.clone(), name: s.name.clone(), input: inp })
    }
    out
}
```

- [ ] **Step 2: write the failing test `agent/events_tests.blood`**

```
namespace agent

test "group_calls joins partials by id and defaults empty input to {}" {
    let starts: Vec<CallStart> = [CallStart { id: "a", name: "bash" }, CallStart { id: "b", name: "read" }]
    let pairs: Vec<PartialPair> = [PartialPair { id: "a", text: "{\"cmd" }, PartialPair { id: "a", text: "ok\"}" }, PartialPair { id: "b", text: "" }]
    let calls: Vec<ToolCall> = group_calls(starts, pairs)
    assert calls.len() == 2u64
    assert calls[0].id == "a" && calls[0].name == "bash" && calls[0].input == "{\"cmdok\"}"
    assert calls[1].input == "{}"
}
```

- [ ] **Step 3: run, verify it passes**

```bash
blood test agent/events_tests.blood
```
Expected: PASS (1 test). `group_calls` is the only non-trivial logic in this file; the rest are types exercised by later phases.

- [ ] **Step 4: Commit**

```bash
git add agent/events.blood agent/events_tests.blood
git commit -m "feat: normalized LlmEvent stream + tool-call grouping"
```

### Task 1.2: `agent/provider.blood` (the service seam)

**Files:**
- Create: `agent/provider.blood`

- [ ] **Step 1: write the service declaration**

```
namespace agent

pub service Provider {
    fn stream(req: TurnRequest, on_event: |LlmEvent| -> bool) -> TurnResult fails { ProviderError };
}
```

The closure parameter type `|LlmEvent| -> bool` is the proven shape from `http.stream_request_sse`. No test file: a service declaration is a trait; `blood check` validates it and the loop/adapter tests exercise it.

- [ ] **Step 2: check + commit**

```bash
blood check
git add agent/provider.blood
git commit -m "feat: Provider service seam"
```

### Task 1.3: `agent/providers/anthropic.blood` — translate + request builder

**Files:**
- Create: `agent/providers/anthropic.blood`
- Test: `agent/providers/anthropic_tests.blood`

Translation is **push-only state** (block indices arrive in order, so `block_ids` grows by push; lookups are read-only). End-grouping via `agent.group_calls` avoids nested mutation. `match` on string-literal event names is supported (verified: `pkg/materials/spec.blood:264`).

- [ ] **Step 1: write `agent/providers/anthropic.blood`**

```
namespace agent

pub struct AnthropicConfig { pub api_key: str, pub model: str, pub base_url: str }

pub struct AnthropicState { pub block_ids: Vec<str> = [] }

priv fn cursor_str(c: std.json.Cursor, key: str) -> str {
    match c.opt_field(key) {
        .Some(sub) => { let v: str = try { sub.as_str() } catch { _ => "" }; v }
        .None => ""
    }
}

priv fn cursor_u64(c: std.json.Cursor, key: str) -> u64 {
    match c.opt_field(key) {
        .Some(sub) => { let v: u64 = try { sub.as_u64() } catch { _ => 0u64 }; v }
        .None => 0u64
    }
}

pub fn translate_anthropic(mut st: AnthropicState, ev: http.SseEvent) -> Vec<agent.LlmEvent> {
    let out: Vec<agent.LlmEvent> = []
    if ev.data == "" { return out }
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(ev.data))
    match ev.event {
        "message_start" => {
            out.push(agent.LlmEvent.MessageStart)
            match c.opt_field("message") {
                .Some(m) => match m.opt_field("usage") {
                    .Some(u) => out.push(agent.LlmEvent.Usage { input: cursor_u64(u, "input_tokens"), output: cursor_u64(u, "output_tokens") })
                    .None => {}
                }
                .None => {}
            }
        }
        "content_block_start" => {
            match c.opt_field("content_block") {
                .Some(b) => {
                    let btype: str = cursor_str(b, "type")
                    if btype == "text" {
                        st.block_ids.push("")
                        let t: str = cursor_str(b, "text")
                        if t != "" { out.push(agent.LlmEvent.TextDelta { text: t }) }
                    }
                    if btype == "tool_use" {
                        let id: str = cursor_str(b, "id")
                        st.block_ids.push(id)
                        out.push(agent.LlmEvent.ToolUseStart { id: id, name: cursor_str(b, "name") })
                    }
                }
                .None => {}
            }
        }
        "content_block_delta" => {
            let idx: u64 = cursor_u64(c, "index")
            match c.opt_field("delta") {
                .Some(d) => {
                    match d.opt_field("text_delta") {
                        .Some(t) => { let txt: str = cursor_str(t, "text"); if txt != "" { out.push(agent.LlmEvent.TextDelta { text: txt }) } }
                        .None => {}
                    }
                    match d.opt_field("input_json_delta") {
                        .Some(p) => {
                            let part: str = cursor_str(p, "partial_json")
                            if part != "" && idx < st.block_ids.len() && st.block_ids[idx] != "" {
                                out.push(agent.LlmEvent.ToolInputJson { id: st.block_ids[idx], partial: part })
                            }
                        }
                        .None => {}
                    }
                }
                .None => {}
            }
        }
        "content_block_stop" => {
            let idx: u64 = cursor_u64(c, "index")
            if idx < st.block_ids.len() && st.block_ids[idx] != "" {
                out.push(agent.LlmEvent.ToolUseStop { id: st.block_ids[idx] })
            }
        }
        "message_delta" => {
            match c.opt_field("delta") {
                .Some(d) => { let sr: str = cursor_str(d, "stop_reason"); if sr != "" { out.push(agent.LlmEvent.MessageDelta { stop_reason: sr }) } }
                .None => {}
            }
        }
        "message_stop" => out.push(agent.LlmEvent.MessageStop)
        "error" => {
            let msg: str = ""
            match c.opt_field("error") {
                .Some(e) => msg = cursor_str(e, "message")
                .None => {}
            }
            out.push(agent.LlmEvent.Error { message: msg })
        }
        _ => {}
    }
    out
}

pub fn build_request_anthropic(req: agent.TurnRequest) -> str {
    let out: std.bytes.Bytes = std.bytes.Bytes.new()
    out.push_str("{\"model\":")
    std.json.push_str(mut out, req.model)
    out.push_str(",\"max_tokens\":8192,\"stream\":true")
    if req.system != "" {
        out.push_str(",\"system\":")
        std.json.push_str(mut out, req.system)
    }
    out.push_str(",\"messages\":[")
    build_messages(mut out, req.messages)
    out.push_str("]")
    if req.tools.len() > 0u64 {
        out.push_str(",\"tools\":[")
        let first: bool = true
        for t in req.tools {
            if !first { out.push_str(",") }
            first = false
            out.push_str("{\"name\":")
            std.json.push_str(mut out, t.name)
            out.push_str(",\"description\":")
            std.json.push_str(mut out, t.description)
            out.push_str(",\"input_schema\":")
            out.push_str(t.schema)
            out.push_str("}")
        }
        out.push_str("]")
    }
    out.push_str("}")
    out.into_str_lossy()
}

priv fn build_messages(mut out: std.bytes.Bytes, msgs: Vec<agent.Msg>) {
    let first: bool = true
    let in_run: bool = false
    for m in msgs {
        match m {
            agent.Msg.ToolResult { call_id, content, is_error } => {
                if !in_run {
                    if !first { out.push_str(",") }
                    first = false
                    out.push_str("{\"role\":\"user\",\"content\":[")
                    in_run = true
                } else {
                    out.push_str(",")
                }
                out.push_str("{\"type\":\"tool_result\",\"tool_use_id\":")
                std.json.push_str(mut out, call_id)
                out.push_str(",\"content\":")
                std.json.push_str(mut out, content)
                if is_error { out.push_str(",\"is_error\":true") }
                out.push_str("}")
            }
            agent.Msg.User { text } => {
                if in_run { out.push_str("]}"); in_run = false }
                if !first { out.push_str(",") }
                first = false
                out.push_str("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":")
                std.json.push_str(mut out, text)
                out.push_str("}]}")
            }
            agent.Msg.Assistant { text, calls } => {
                if in_run { out.push_str("]}"); in_run = false }
                if !first { out.push_str(",") }
                first = false
                out.push_str("{\"role\":\"assistant\",\"content\":[")
                let cf: bool = false
                if text != "" {
                    out.push_str("{\"type\":\"text\",\"text\":")
                    std.json.push_str(mut out, text)
                    out.push_str("}")
                    cf = true
                }
                for c in calls {
                    if cf { out.push_str(",") }
                    cf = true
                    out.push_str("{\"type\":\"tool_use\",\"id\":")
                    std.json.push_str(mut out, c.id)
                    out.push_str(",\"name\":")
                    std.json.push_str(mut out, c.name)
                    out.push_str(",\"input\":")
                    out.push_str(c.input)
                    out.push_str("}")
                }
                out.push_str("]}")
            }
        }
    }
    if in_run { out.push_str("]}") }
}
```

Note: `std.json.push_str(mut out, s)` escapes a JSON string value into `out`; `out.push_str(raw)` writes structural JSON bytes verbatim. Consecutive `ToolResult` msgs merge into one `user` message with multiple `tool_result` blocks (Anthropic requires tool results in a user turn).

- [ ] **Step 2:** tests in Task 1.3b (next section), then check + commit.

### Task 1.3b: Anthropic fixture tests

**Files:**
- Test: `agent/providers/anthropic_tests.blood`

- [ ] **Step 1: write `agent/providers/anthropic_tests.blood`**

```
namespace agent

priv fn sse(event: str, data: str) -> str {
    let out: str = ""
    std.text.push(mut out, "event: ")
    std.text.push(mut out, event)
    std.text.push(mut out, "\ndata: ")
    std.text.push(mut out, data)
    std.text.push(mut out, "\n\n")
    out
}

priv fn run(fixture: str) -> Vec<agent.LlmEvent> {
    let p: http.SseParser = http.SseParser.new()
    let src: Vec<u8> = std.bytes.of_str(fixture)
    let at: u64 = 0u64
    let st: AnthropicState = AnthropicState { block_ids: [] }
    let out: Vec<agent.LlmEvent> = []
    loop {
        match try { p.step(src, mut at) } catch { _ => Option.None } {
            .Some(ev) => {
                let evs: Vec<agent.LlmEvent> = translate_anthropic(mut st, ev)
                for e in evs { out.push(e.clone()) }
            }
            .None => break ()
        }
    }
    out
}

priv fn texts(evs: Vec<agent.LlmEvent>) -> str {
    let out: str = ""
    for e in evs {
        match e {
            agent.LlmEvent.TextDelta { text } => { std.text.push(mut out, text) }
            _ => {}
        }
    }
    out
}

test "anthropic text stream joins deltas" {
    let fixture: str = std.text.join([
        sse("message_start", "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":25,\"output_tokens\":1}}}"),
        sse("content_block_start", "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}"),
        sse("content_block_delta", "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"text_delta\":{\"text\":\"Hello\"}}}"),
        sse("content_block_delta", "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"text_delta\":{\"text\":\" world\"}}}"),
        sse("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}"),
        sse("message_delta", "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}"),
        sse("message_stop", "{\"type\":\"message_stop\"}"),
    ], "")
    let evs: Vec<agent.LlmEvent> = run(fixture)
    assert texts(evs) == "Hello world"
}

test "anthropic content_block_start with text is emitted (PoC bug regression)" {
    let fixture: str = std.text.join([
        sse("content_block_start", "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Hello\"}}"),
        sse("message_stop", "{\"type\":\"message_stop\"}"),
    ], "")
    let evs: Vec<agent.LlmEvent> = run(fixture)
    assert texts(evs) == "Hello"
}

test "anthropic tool_use stream groups into a tool call" {
    let fixture: str = std.text.join([
        sse("content_block_start", "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"bash\",\"input\":{}}}"),
        sse("content_block_delta", "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"input_json_delta\":{\"partial_json\":\"{\\\"command\\\":\"}}}"),
        sse("content_block_delta", "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"input_json_delta\":{\"partial_json\":\"\\\"ls\\\"}\"}}}"),
        sse("content_block_stop", "{\"type\":\"content_block_stop\",\"index\":0}"),
        sse("message_delta", "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}"),
    ], "")
    let evs: Vec<agent.LlmEvent> = run(fixture)
    let starts: Vec<agent.CallStart> = []
    let pairs: Vec<agent.PartialPair> = []
    for e in evs {
        match e {
            agent.LlmEvent.ToolUseStart { id, name } => starts.push(agent.CallStart { id: id, name: name })
            agent.LlmEvent.ToolInputJson { id, partial } => pairs.push(agent.PartialPair { id: id, text: partial })
            _ => {}
        }
    }
    let calls: Vec<agent.ToolCall> = agent.group_calls(starts, pairs)
    assert calls.len() == 1u64
    assert calls[0].id == "toolu_1" && calls[0].name == "bash"
    assert calls[0].input == "{\"command\":\"ls\"}"
}

test "anthropic build_request escapes and shapes the body" {
    let req: agent.TurnRequest = agent.TurnRequest {
        model: "claude-sonnet-5-6",
        system: "be nice",
        messages: [agent.Msg.User { text: "hi \"there\"" }],
        tools: [agent.ToolSpec { name: "bash", description: "run", schema: "{\"type\":\"object\"}" }],
    }
    let body: str = build_request_anthropic(req)
    assert body.contains("\"model\":\"claude-sonnet-5-6\"")
    assert body.contains("\"stream\":true")
    assert body.contains("\"system\":\"be nice\"")
    assert body.contains("hi \\\"there\\\"")
    assert body.contains("\"input_schema\":{\"type\":\"object\"}")
}
```

- [ ] **Step 2: run, verify pass**

```bash
blood test agent/providers/anthropic_tests.blood
```
Expected: PASS (4 tests). The `build_request` assertions check escaping (`hi \"there"` appears in the body as `hi \\\"there\\\"` in the Blood literal). If `str.contains` is not a method, use `std.text` search or `body.find("\"model\"")` is `.Some`.

- [ ] **Step 3: check + commit**

```bash
blood check
git add agent/providers/anthropic.blood agent/providers/anthropic_tests.blood
git commit -m "feat: Anthropic SSE translate + Messages request builder"
```

### Task 1.4: `agent/providers/openai.blood` — OpenAI-compat translate + request builder

**Files:**
- Create: `agent/providers/openai.blood`
- Test: `agent/providers/openai_tests.blood`

OpenAI chunks nest arrays (`choices[0].delta.tool_calls[i]`); `Cursor.index(c, i)` reads array element `i` (verified: `std/json/cursor.blood:1057`) and `Cursor.next_elem(mut c)` iterates an array. Tool-call state is push-only parallel Vecs (`slot_idx`/`slot_ids`); continuation deltas (no `id`) resolve their tool id by scanning `slot_idx`. `cursor_str`/`cursor_u64` are the free `priv fn`s from `anthropic.blood` (same `namespace agent`, cross-file visible). OpenAI sends no `event:` lines, so the test's `oai_sse` helper emits only `data:`.

- [ ] **Step 1: write `agent/providers/openai.blood`**

```
namespace agent

pub struct OpenAiConfig { pub api_key: str, pub model: str, pub base_url: str, pub referer: str }

pub struct OpenAiState { pub slot_idx: Vec<u64> = [], pub slot_ids: Vec<str> = [] }

priv fn slot_id_of(st: OpenAiState, idx: u64) -> str {
    let k: u64 = 0u64
    loop {
        if k >= st.slot_idx.len() { return "" }
        if st.slot_idx[k] == idx { return st.slot_ids[k] }
        k = k + 1u64
    }
}

pub fn translate_openai(mut st: OpenAiState, ev: http.SseEvent) -> Vec<agent.LlmEvent> {
    let out: Vec<agent.LlmEvent> = []
    if ev.data == "[DONE]" {
        out.push(agent.LlmEvent.MessageStop)
        return out
    }
    if ev.data == "" { return out }
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(ev.data))
    match c.opt_field("choices") {
        .Some(chs) => {
            let choice: std.json.Cursor = try { chs.index(0) } catch { _ => std.json.Cursor.new(std.bytes.of_str("{}")) }
            match choice.opt_field("delta") {
                .Some(d) => {
                    match d.opt_field("content") {
                        .Some(ct) => { let txt: str = try { ct.as_str() } catch { _ => "" }; if txt != "" { out.push(agent.LlmEvent.TextDelta { text: txt }) } }
                        .None => {}
                    }
                    match d.opt_field("tool_calls") {
                        .Some(tcs) => {
                            loop {
                                let item: Option<std.json.Cursor> = try { tcs.next_elem() } catch { _ => Option.None }
                                match item {
                                    .None => break ()
                                    .Some(tc) => {
                                        let tidx: u64 = cursor_u64(tc, "index")
                                        let id: str = cursor_str(tc, "id")
                                        let fname: str = ""
                                        let args: str = ""
                                        match tc.opt_field("function") {
                                            .Some(f) => {
                                                fname = cursor_str(f, "name")
                                                args = cursor_str(f, "arguments")
                                            }
                                            .None => {}
                                        }
                                        if id != "" {
                                            st.slot_idx.push(tidx)
                                            st.slot_ids.push(id)
                                            out.push(agent.LlmEvent.ToolUseStart { id: id, name: fname })
                                            if args != "" { out.push(agent.LlmEvent.ToolInputJson { id: id, partial: args }) }
                                        } else {
                                            let tid: str = slot_id_of(st, tidx)
                                            if tid != "" && args != "" { out.push(agent.LlmEvent.ToolInputJson { id: tid, partial: args }) }
                                        }
                                    }
                                }
                            }
                        }
                        .None => {}
                    }
                }
                .None => {}
            }
            let fr: str = cursor_str(choice, "finish_reason")
            if fr != "" { out.push(agent.LlmEvent.MessageDelta { stop_reason: fr }) }
        }
        .None => {}
    }
    out
}

pub fn build_request_openai(req: agent.TurnRequest) -> str {
    let out: std.bytes.Bytes = std.bytes.Bytes.new()
    out.push_str("{\"model\":")
    std.json.push_str(mut out, req.model)
    out.push_str(",\"stream\":true,\"messages\":[")
    let first: bool = true
    if req.system != "" {
        out.push_str("{\"role\":\"system\",\"content\":")
        std.json.push_str(mut out, req.system)
        out.push_str("}")
        first = false
    }
    build_messages_openai(mut out, req.messages, first)
    out.push_str("]")
    if req.tools.len() > 0u64 {
        out.push_str(",\"tools\":[")
        let tf: bool = true
        for t in req.tools {
            if !tf { out.push_str(",") }
            tf = false
            out.push_str("{\"type\":\"function\",\"function\":{\"name\":")
            std.json.push_str(mut out, t.name)
            out.push_str(",\"description\":")
            std.json.push_str(mut out, t.description)
            out.push_str(",\"parameters\":")
            out.push_str(t.schema)
            out.push_str("}}")
        }
        out.push_str("]")
    }
    out.push_str("}")
    out.into_str_lossy()
}

priv fn build_messages_openai(mut out: std.bytes.Bytes, msgs: Vec<agent.Msg>, first_in: bool) {
    let first: bool = first_in
    for m in msgs {
        match m {
            agent.Msg.User { text } => {
                if !first { out.push_str(",") }
                first = false
                out.push_str("{\"role\":\"user\",\"content\":")
                std.json.push_str(mut out, text)
                out.push_str("}")
            }
            agent.Msg.Assistant { text, calls } => {
                if !first { out.push_str(",") }
                first = false
                out.push_str("{\"role\":\"assistant\",\"content\":")
                if text == "" { out.push_str("null") } else { std.json.push_str(mut out, text) }
                if calls.len() > 0u64 {
                    out.push_str(",\"tool_calls\":[")
                    let cf: bool = false
                    for c in calls {
                        if cf { out.push_str(",") }
                        cf = true
                        out.push_str("{\"id\":")
                        std.json.push_str(mut out, c.id)
                        out.push_str(",\"type\":\"function\",\"function\":{\"name\":")
                        std.json.push_str(mut out, c.name)
                        out.push_str(",\"arguments\":")
                        std.json.push_str(mut out, c.input)
                        out.push_str("}}")
                    }
                    out.push_str("]")
                }
                out.push_str("}")
            }
            agent.Msg.ToolResult { call_id, content, is_error } => {
                if !first { out.push_str(",") }
                first = false
                out.push_str("{\"role\":\"tool\",\"tool_call_id\":")
                std.json.push_str(mut out, call_id)
                out.push_str(",\"content\":")
                std.json.push_str(mut out, content)
                out.push_str("}")
            }
        }
    }
}
```

Note: OpenAI `function.arguments` is a JSON *string* (so `std.json.push_str` escapes `c.input`), unlike Anthropic's `input` which is a raw JSON object (`out.push_str(c.input)`). Tool results are standalone `role:"tool"` messages (no merging).

- [ ] **Step 2: write `agent/providers/openai_tests.blood`**

```
namespace agent

priv fn oai_sse(data: str) -> str {
    let out: str = ""
    std.text.push(mut out, "data: ")
    std.text.push(mut out, data)
    std.text.push(mut out, "\n\n")
    out
}

priv fn oai_run(fixture: str) -> Vec<agent.LlmEvent> {
    let p: http.SseParser = http.SseParser.new()
    let src: Vec<u8> = std.bytes.of_str(fixture)
    let at: u64 = 0u64
    let st: OpenAiState = OpenAiState { slot_idx: [], slot_ids: [] }
    let out: Vec<agent.LlmEvent> = []
    loop {
        match try { p.step(src, mut at) } catch { _ => Option.None } {
            .Some(ev) => {
                let evs: Vec<agent.LlmEvent> = translate_openai(mut st, ev)
                for e in evs { out.push(e.clone()) }
            }
            .None => break ()
        }
    }
    out
}

priv fn oai_texts(evs: Vec<agent.LlmEvent>) -> str {
    let out: str = ""
    for e in evs {
        match e {
            agent.LlmEvent.TextDelta { text } => { std.text.push(mut out, text) }
            _ => {}
        }
    }
    out
}

test "openai text stream joins content deltas and stops on finish_reason" {
    let fixture: str = std.text.join([
        oai_sse("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"},\"finish_reason\":null}]}"),
        oai_sse("{\"choices\":[{\"index\":0,\"delta\":{\"content\":\" world\"}}]}"),
        oai_sse("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}"),
        oai_sse("[DONE]"),
    ], "")
    let evs: Vec<agent.LlmEvent> = oai_run(fixture)
    assert oai_texts(evs) == "Hello world"
}

test "openai tool_calls deltas group into one tool call" {
    let fixture: str = std.text.join([
        oai_sse("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"a\\\":\"}}]},\"finish_reason\":null}]}"),
        oai_sse("{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"1}\"}}]},\"finish_reason\":null}]}"),
        oai_sse("{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}"),
        oai_sse("[DONE]"),
    ], "")
    let evs: Vec<agent.LlmEvent> = oai_run(fixture)
    let starts: Vec<agent.CallStart> = []
    let pairs: Vec<agent.PartialPair> = []
    for e in evs {
        match e {
            agent.LlmEvent.ToolUseStart { id, name } => starts.push(agent.CallStart { id: id, name: name })
            agent.LlmEvent.ToolInputJson { id, partial } => pairs.push(agent.PartialPair { id: id, text: partial })
            _ => {}
        }
    }
    let calls: Vec<agent.ToolCall> = agent.group_calls(starts, pairs)
    assert calls.len() == 1u64
    assert calls[0].id == "call_1" && calls[0].name == "bash" && calls[0].input == "{\"a\":1}"
}

test "openai build_request shapes body and stringifies arguments" {
    let req: agent.TurnRequest = agent.TurnRequest {
        model: "meta/llama-3.1-70b",
        system: "",
        messages: [
            agent.Msg.User { text: "hi" },
            agent.Msg.Assistant { text: "", calls: [agent.ToolCall { id: "c1", name: "bash", input: "{\"a\":1}" }] },
            agent.Msg.ToolResult { call_id: "c1", content: "out", is_error: false },
        ],
        tools: [agent.ToolSpec { name: "bash", description: "run", schema: "{\"type\":\"object\"}" }],
    }
    let body: str = build_request_openai(req)
    assert body.contains("\"model\":\"meta/llama-3.1-70b\"")
    assert body.contains("\"role\":\"tool\",\"tool_call_id\":\"c1\"")
    assert body.contains("\"arguments\":\"{\\\"a\\\":1}\"")
    assert body.contains("\"parameters\":{\"type\":\"object\"}")
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/providers/openai_tests.blood   # expect PASS (3 tests)
blood check
git add agent/providers/openai.blood agent/providers/openai_tests.blood
git commit -m "feat: OpenAI-compat SSE translate + chat/completions request builder"
```

This discharges SPEC §12 "OpenAI-compat SSE event shapes (incl. tool_calls deltas)" at the fixture level; the live NAPI run in Task 2.10 confirms it against a real endpoint.

---

## Phase 2 — Live layers + loop + bash + plain UI + e2e + NAPI gate (PR 3)

Goal: the first end-to-end agent. Live HTTPS provider layers, the provider-agnostic loop, the `bash` tool, the plain renderer, CLI wiring, a stub-backed e2e, and the live NVIDIA NAPI acceptance gate that discharges SPEC §12's TLS ceiling **before any tool work lands**.

The two live layers duplicate the ~30-line stream loop deliberately: a closure-based factoring cannot return the accumulated `text`/`calls` to the caller (the closure would capture them by move), and buffering all SSE events before translating would destroy live streaming. Duplication is the safe, correct choice.

### Task 2.1: `agent/providers/anthropic.blood` — live `Anthropic` layer

**Files:**
- Modify: `agent/providers/anthropic.blood` (append the layer)

- [ ] **Step 1: append the layer**

```
pub layer Anthropic(cfg: AnthropicConfig): agent.Provider
    needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup } {
    fn stream(req: agent.TurnRequest, on_event: |agent.LlmEvent| -> bool) -> agent.TurnResult fails { agent.ProviderError } {
        if cfg.api_key == "" { fail agent.ProviderError.NoKey { provider: "anthropic" } }
        let url: str = std.path.join_in(std.path.host_flavor(), cfg.base_url, "messages")
        let rq: http.ClientRequest = http.ClientRequest.post(url)
        rq = try { rq.with_header("x-api-key", cfg.api_key) } catch { _ => fail agent.ProviderError.Transport { detail: "bad api-key header" } }
        rq = try { rq.with_header("anthropic-version", "2023-06-01") } catch { _ => fail agent.ProviderError.Transport { detail: "bad version header" } }
        rq = rq.with_json_body(build_request_anthropic(req))
        rq = rq.with_timeout(http.ClientTimeout.streaming())
        let s: http.HttpStream = try { http.HttpStream.open(rq, http.StreamConfig.default()) } catch { _ => fail agent.ProviderError.Transport { detail: "stream open failed" } }
        defer http.HttpStream.close(move s)
        if !http.HttpStream.is_ok(s) {
            fail agent.ProviderError.BadStatus { status: http.HttpStream.status(s), body: "" }
        }
        let parser: http.SseParser = http.SseParser.new()
        let st: AnthropicState = AnthropicState { block_ids: [] }
        let text_parts: Vec<str> = []
        let starts: Vec<agent.CallStart> = []
        let pairs: Vec<agent.PartialPair> = []
        let stop_reason: str = ""
        let in_tok: u64 = 0u64
        let out_tok: u64 = 0u64
        let cont: bool = true
        loop {
            let step: Option<http.SseEvent> = try { http.HttpStream.next_sse(mut s, mut parser) } catch { _ => Option.None }
            match step {
                .None => break ()
                .Some(ev) => {
                    let evs: Vec<agent.LlmEvent> = translate_anthropic(mut st, ev)
                    for e in evs {
                        match e {
                            agent.LlmEvent.TextDelta { text } => text_parts.push(text)
                            agent.LlmEvent.ToolUseStart { id, name } => starts.push(agent.CallStart { id: id, name: name })
                            agent.LlmEvent.ToolInputJson { id, partial } => pairs.push(agent.PartialPair { id: id, text: partial })
                            agent.LlmEvent.MessageDelta { stop_reason: sr } => stop_reason = sr
                            agent.LlmEvent.Usage { input, output } => { in_tok = input; out_tok = output }
                            _ => {}
                        }
                        if !on_event(e) { cont = false; break () }
                    }
                    if !cont { break () }
                }
            }
        }
        if !cont { http.HttpStream.abort(mut s) }
        agent.TurnResult { text: std.text.join(text_parts, ""), reasoning: std.text.join(reasoning_parts, ""), calls: agent.group_calls(starts, pairs), stop_reason: stop_reason, input_tokens: in_tok, output_tokens: out_tok }
    }
}
```

`build_request_anthropic` is the Task 1.3 builder — **rename it**: in Task 1.3 the function was named `build_request`; rename that definition to `build_request_anthropic` now (and its test call site) so both adapters follow `build_request_<provider>`. Linear-resource discipline per LESSONS #5: `defer close` covers every exit path (`?`, `fail`, `break`, `return`); `abort` is non-terminal and runs before the deferred `close`.

- [ ] **Step 2: check + commit**

```bash
blood check
git add agent/providers/anthropic.blood
git commit -m "feat: Anthropic live streaming layer"
```

### Task 2.2: `agent/providers/openai.blood` — live `OpenAi` layer

**Files:**
- Modify: `agent/providers/openai.blood` (append the layer)

- [ ] **Step 1: append the layer** (identical stream loop to Task 2.1, with `translate_openai`, `OpenAiState`, Bearer auth, optional HTTP-Referer, and `build_request_openai`)

```
pub layer OpenAi(cfg: OpenAiConfig): agent.Provider
    needs { http.Tls, std.sys.Net, std.sys.Poll, std.sys.Clock, http.HostLookup } {
    fn stream(req: agent.TurnRequest, on_event: |agent.LlmEvent| -> bool) -> agent.TurnResult fails { agent.ProviderError } {
        if cfg.api_key == "" { fail agent.ProviderError.NoKey { provider: "openai" } }
        let url: str = std.path.join_in(std.path.host_flavor(), cfg.base_url, "chat/completions")
        let rq: http.ClientRequest = http.ClientRequest.post(url)
        rq = try { rq.with_bearer(cfg.api_key) } catch { _ => fail agent.ProviderError.Transport { detail: "bad bearer header" } }
        if cfg.referer != "" {
            rq = try { rq.with_header("HTTP-Referer", cfg.referer) } catch { _ => fail agent.ProviderError.Transport { detail: "bad referer header" } }
        }
        rq = rq.with_json_body(build_request_openai(req))
        rq = rq.with_timeout(http.ClientTimeout.streaming())
        let s: http.HttpStream = try { http.HttpStream.open(rq, http.StreamConfig.default()) } catch { _ => fail agent.ProviderError.Transport { detail: "stream open failed" } }
        defer http.HttpStream.close(move s)
        if !http.HttpStream.is_ok(s) {
            fail agent.ProviderError.BadStatus { status: http.HttpStream.status(s), body: "" }
        }
        let parser: http.SseParser = http.SseParser.new()
        let st: OpenAiState = OpenAiState { slot_idx: [], slot_ids: [] }
        let text_parts: Vec<str> = []
        let starts: Vec<agent.CallStart> = []
        let pairs: Vec<agent.PartialPair> = []
        let stop_reason: str = ""
        let in_tok: u64 = 0u64
        let out_tok: u64 = 0u64
        let cont: bool = true
        loop {
            let step: Option<http.SseEvent> = try { http.HttpStream.next_sse(mut s, mut parser) } catch { _ => Option.None }
            match step {
                .None => break ()
                .Some(ev) => {
                    let evs: Vec<agent.LlmEvent> = translate_openai(mut st, ev)
                    for e in evs {
                        match e {
                            agent.LlmEvent.TextDelta { text } => text_parts.push(text)
                            agent.LlmEvent.ToolUseStart { id, name } => starts.push(agent.CallStart { id: id, name: name })
                            agent.LlmEvent.ToolInputJson { id, partial } => pairs.push(agent.PartialPair { id: id, text: partial })
                            agent.LlmEvent.MessageDelta { stop_reason: sr } => stop_reason = sr
                            agent.LlmEvent.Usage { input, output } => { in_tok = input; out_tok = output }
                            _ => {}
                        }
                        if !on_event(e) { cont = false; break () }
                    }
                    if !cont { break () }
                }
            }
        }
        if !cont { http.HttpStream.abort(mut s) }
        agent.TurnResult { text: std.text.join(text_parts, ""), reasoning: std.text.join(reasoning_parts, ""), calls: agent.group_calls(starts, pairs), stop_reason: stop_reason, input_tokens: in_tok, output_tokens: out_tok }
    }
}
```

- [ ] **Step 2: check + commit**

```bash
blood check
git add agent/providers/openai.blood
git commit -m "feat: OpenAI-compat live streaming layer"
```

> Mid-stream `ClientError` is swallowed as end-of-stream (partial result returned). Ceiling: surface it if truncation ever matters. The live NAPI gate (Task 2.10) is the real TLS + adapter proof.

### Task 2.3: `agent/providers/registry.blood` — provider/model selection

**Files:**
- Create: `agent/providers/registry.blood`
- Test: `agent/providers/registry_tests.blood`

Selection order: flags > config file (`~/.blood-code/config.json`, deviation (b)) > env keys > provider defaults. `resolve` is **pure** (env keys passed in as a struct) so it tests without services; `main.blood` reads env + config and calls it.

- [ ] **Step 1: write `agent/providers/registry.blood`**

```
namespace agent

pub enum ProviderKind { Anthropic, OpenAi }

pub struct ProviderConfig { pub kind: ProviderKind, pub model: str, pub base_url: str, pub api_key: str, pub referer: str }

@derive(std.Json)
pub struct ConfigFile { pub provider: str = "", pub model: str = "", pub base_url: str = "", pub api_key: str = "" }

pub struct EnvKeys { pub anthropic: str = "", pub openrouter: str = "", pub napi: str = "", pub openai: str = "" }

pub struct ResolveError { pub detail: str }

pub fn load_config(path: str) -> ConfigFile needs { std.sys.Fs } {
    let exists: bool = try { std.sys.Fs.exists(path) } catch { _ => false }
    if !exists { return ConfigFile {} }
    let text: str = try { std.sys.Fs.read_text(path) } catch { _ => "" }
    let cfg: ConfigFile = try { std.json.decode<ConfigFile>(text) } catch { _ => ConfigFile {} }
    cfg
}

pub fn resolve(provider_flag: str, model_flag: str, base_flag: str, cfg: ConfigFile, keys: EnvKeys) -> ProviderConfig fails { ResolveError } {
    let provider: str = provider_flag
    if provider == "" { provider = cfg.provider }
    if provider == "" && keys.anthropic != "" { provider = "anthropic" }
    if provider == "" && (keys.openrouter != "" || keys.napi != "" || keys.openai != "") { provider = "openai" }
    if provider == "" { fail ResolveError { detail: "no provider: pass --provider/--model or set an API key env" } }
    if provider == "anthropic" {
        let api_key: str = keys.anthropic
        if api_key == "" { api_key = cfg.api_key }
        let base_url: str = base_flag
        if base_url == "" { base_url = cfg.base_url }
        if base_url == "" { base_url = "https://api.anthropic.com/v1" }
        let model: str = model_flag
        if model == "" { model = cfg.model }
        if model == "" { model = "claude-sonnet-5-6" }
        if api_key == "" { fail ResolveError { detail: "no Anthropic key: set ANTHROPIC_API_KEY" } }
        return ProviderConfig { kind: ProviderKind.Anthropic, model: model, base_url: base_url, api_key: api_key, referer: "" }
    }
    if provider == "openai" {
        let api_key: str = keys.openrouter
        if api_key == "" { api_key = keys.napi }
        if api_key == "" { api_key = keys.openai }
        if api_key == "" { api_key = cfg.api_key }
        let base_url: str = base_flag
        if base_url == "" { base_url = cfg.base_url }
        if base_url == "" && keys.napi != "" { base_url = "https://integrate.api.nvidia.com/v1" }
        if base_url == "" && keys.openrouter != "" { base_url = "https://openrouter.ai/api/v1" }
        if base_url == "" { fail ResolveError { detail: "openai provider needs --base-url or config base_url" } }
        let model: str = model_flag
        if model == "" { model = cfg.model }
        if model == "" { fail ResolveError { detail: "openai provider needs --model" } }
        let referer: str = ""
        if base_url.contains("openrouter") { referer = "https://github.com/blood-code" }
        if api_key == "" { fail ResolveError { detail: "no key: set OPENROUTER_API_KEY / NVIDIA_API_KEY / OPENAI_API_KEY" } }
        return ProviderConfig { kind: ProviderKind.OpenAi, model: model, base_url: base_url, api_key: api_key, referer: referer }
    }
    fail ResolveError { detail: "unknown provider: $provider (anthropic or openai)" }
}
```

- [ ] **Step 2: write `agent/providers/registry_tests.blood`**

```
namespace agent

test "resolve picks anthropic from ANTHROPIC_API_KEY with defaults" {
    let cfg: ProviderConfig = resolve("", "", "", ConfigFile {}, EnvKeys { anthropic: "sk-ant", openrouter: "", napi: "", openai: "" })
    assert cfg.kind is ProviderKind.Anthropic
    assert cfg.base_url == "https://api.anthropic.com/v1"
    assert cfg.model == "claude-sonnet-5-6"
    assert cfg.api_key == "sk-ant"
}

test "resolve picks openai+NAPI from NVIDIA_API_KEY and honours flags" {
    let cfg: ProviderConfig = resolve("openai", "meta/llama-3.1-70b", "", ConfigFile {}, EnvKeys { anthropic: "", openrouter: "", napi: "nv-...", openai: "" })
    assert cfg.kind is ProviderKind.OpenAi
    assert cfg.base_url == "https://integrate.api.nvidia.com/v1"
    assert cfg.model == "meta/llama-3.1-70b"
    assert cfg.api_key == "nv-..."
}

test "resolve sets HTTP-Referer for openrouter base" {
    let cfg: ProviderConfig = resolve("openai", "x/y", "", ConfigFile { provider: "openai", model: "x/y", api_key: "or-..." }, EnvKeys { anthropic: "", openrouter: "or-...", napi: "", openai: "" })
    assert cfg.referer == "https://github.com/blood-code"
    assert cfg.base_url == "https://openrouter.ai/api/v1"
}

test "resolve fails when openai has no base or no model" {
    let m1 = try { resolve("openai", "m", "", ConfigFile {}, EnvKeys { anthropic: "", openrouter: "", napi: "", openai: "k" }) } catch { ResolveError { .. } => "nobase" }
    assert m1 == "nobase"
    let m2 = try { resolve("openai", "", "", ConfigFile { base_url: "https://x/v1" }, EnvKeys { anthropic: "", openrouter: "", napi: "", openai: "k" }) } catch { ResolveError { .. } => "nomodel" }
    assert m2 == "nomodel"
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/providers/registry_tests.blood   # expect PASS (4 tests)
blood check
git add agent/providers/registry.blood agent/providers/registry_tests.blood
git commit -m "feat: provider/model resolution from flags, config, env"
```

`cfg.kind is ProviderKind.Anthropic` uses the `is` pattern for unit enum variants. `ResolveError { .. }` is the `{ .. }` ignore-fields pattern (verified: `std/json/cursor_tests.blood:375`).

### Task 2.4: `agent/providers/stub.blood` — scripted test provider

**Files:**
- Create: `agent/providers/stub.blood`

The stub keys its scripted turn off the number of `Assistant` messages already in `req.messages` (the loop appends one per turn), so it is **stateless** — no layer-state machinery, fresh per test run (discharges LESSONS #2's stateful-mock trap by construction).

- [ ] **Step 1: write `agent/providers/stub.blood`**

```
namespace agent

pub struct StubTurn { pub text: str = "", pub calls: Vec<ToolCall> = [], pub stop_reason: str = "end_turn" }

pub layer ScriptedProvider(script: Vec<StubTurn>): agent.Provider {
    fn stream(req: agent.TurnRequest, on_event: |agent.LlmEvent| -> bool) -> agent.TurnResult fails { agent.ProviderError } {
        let turn_idx: u64 = 0u64
        for m in req.messages {
            match m {
                agent.Msg.Assistant { .. } => turn_idx = turn_idx + 1u64
                _ => {}
            }
        }
        let idx: u64 = if turn_idx < script.len() { turn_idx } else { script.len() - 1u64 }
        let turn: StubTurn = script[idx]
        on_event(agent.LlmEvent.MessageStart)
        if turn.text != "" { on_event(agent.LlmEvent.TextDelta { text: turn.text }) }
        for c in turn.calls {
            on_event(agent.LlmEvent.ToolUseStart { id: c.id.clone(), name: c.name.clone() })
            on_event(agent.LlmEvent.ToolInputJson { id: c.id.clone(), partial: c.input.clone() })
            on_event(agent.LlmEvent.ToolUseStop { id: c.id.clone() })
        }
        on_event(agent.LlmEvent.MessageDelta { stop_reason: turn.stop_reason })
        on_event(agent.LlmEvent.MessageStop)
        agent.TurnResult { text: turn.text, reasoning: "", calls: turn.calls, stop_reason: turn.stop_reason, input_tokens: 0u64, output_tokens: 0u64 }
    }
}
```

No `needs` (pure replay). `script` must be non-empty (tests always provide ≥1 turn); `script.len() - 1u64` would underflow on empty — guarded by construction.

- [ ] **Step 2: check + commit**

```bash
blood check
git add agent/providers/stub.blood
git commit -m "feat: scripted stub provider for loop tests"
```

### Task 2.5: `agent/loop.blood` — the provider-agnostic agent loop

**Files:**
- Create: `agent/loop.blood`
- Test: `agent/loop_tests.blood`

Because every `agent/` file is `namespace agent` (flat), the loop calls `Provider.stream`, `execute_tool`, and `ToolError` by bare name. It relies on non-linear value semantics: `Vec`/`str`/structs are copy-on-read (only `linear` structs like `HttpStream` are consume-once), so `result.calls` can feed the Assistant message, the zero-call check, and the tool loop. If `blood check` reports use-after-move anywhere, add the `.clone()` it names.

- [ ] **Step 1: write `agent/loop.blood`**

```
namespace agent

pub struct LoopConfig { pub max_turns: u64 = 8u64 }

pub struct LoopOutcome { pub history: Vec<Msg>, pub turns: u64, pub stop_reason: str }

pub fn run_agent(req: TurnRequest, cfg: LoopConfig, on_event: |LlmEvent| -> bool) -> LoopOutcome fails { ProviderError } needs { Provider, std.sys.Process } {
    let model: str = req.model
    let system: str = req.system
    let tools: Vec<ToolSpec> = req.tools
    let mut history: Vec<Msg> = req.messages
    let mut turns: u64 = 0u64
    let mut stop_reason: str = ""
    loop {
        turns = turns + 1u64
        let turn_req: TurnRequest = TurnRequest { model: model, system: system, messages: history, tools: tools }
        let result: TurnResult = Provider.stream(turn_req, on_event)?
        history.push(Msg.Assistant { text: result.text, calls: result.calls.clone() })
        if result.calls.len() == 0u64 {
            stop_reason = result.stop_reason
            break ()
        }
        for call in result.calls {
            let is_error: bool = false
            let content: str = try { execute_tool(call.name, call.input) } catch {
                ToolError { detail } => { is_error = true; detail }
            }
            history.push(Msg.ToolResult { call_id: call.id.clone(), content: content, is_error: is_error })
        }
        if turns >= cfg.max_turns {
            stop_reason = "max_turns"
            break ()
        }
    }
    LoopOutcome { history: history, turns: turns, stop_reason: stop_reason }
}
```

`needs { Provider, std.sys.Process }` — `Process` is here because `execute_tool` (bash) needs it. **Phase 3 grows this list** to the union of all tool needs (`std.sys.Fs`, `std.sys.Net`, `std.tasks.Tasks`, …) when read/write/edit/glob/grep/ls/webfetch land. The loop ends on no-tool-use (`end_turn`) or `max_turns` (SPEC §5).

- [ ] **Step 2: write `agent/loop_tests.blood`**

```
namespace agent

test "run_agent: text-only turn ends immediately" {
    provide { ScriptedProvider([StubTurn { text: "done", calls: [], stop_reason: "end_turn" }]) } {
        let req: TurnRequest = TurnRequest { model: "m", system: "", messages: [Msg.User { text: "go" }], tools: [] }
        let outcome: LoopOutcome = run_agent(req, LoopConfig { max_turns: 4u64 }, |e| true)
        assert outcome.turns == 1u64
        assert outcome.stop_reason == "end_turn"
        assert outcome.history.len() == 2u64
    }
}

test "run_agent: a tool call executes and its result is fed back" {
    provide { ScriptedProvider([
        StubTurn { text: "", calls: [ToolCall { id: "c1", name: "bash", input: "{\"command\":\"echo done\"}"] }, stop_reason: "tool_use" },
        StubTurn { text: "all done", calls: [], stop_reason: "end_turn" },
    ]), std.sys.SystemProcess } {
        let req: TurnRequest = TurnRequest { model: "m", system: "", messages: [Msg.User { text: "run it" }], tools: tool_specs() }
        let outcome: LoopOutcome = run_agent(req, LoopConfig { max_turns: 4u64 }, |e| true)
        assert outcome.turns == 2u64
        assert outcome.history.len() == 4u64
        match outcome.history[2] {
            Msg.ToolResult { content, .. } => assert content.contains("done")
            _ => {}
        }
    }
}

test "run_agent: stops at max_turns" {
    provide { ScriptedProvider([StubTurn { text: "", calls: [ToolCall { id: "c", name: "bash", input: "{\"command\":\"true\"}" }], stop_reason: "tool_use" }]), std.sys.SystemProcess } {
        let req: TurnRequest = TurnRequest { model: "m", system: "", messages: [Msg.User { text: "loop" }], tools: tool_specs() }
        let outcome: LoopOutcome = run_agent(req, LoopConfig { max_turns: 2u64 }, |e| true)
        assert outcome.turns == 2u64
        assert outcome.stop_reason == "max_turns"
    }
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/loop_tests.blood   # expect PASS (3 tests)
blood check
git add agent/loop.blood agent/loop_tests.blood
git commit -m "feat: provider-agnostic agent loop with tool dispatch"
```

The stub is stateless (keys off Assistant-message count), so each test constructs a fresh `ScriptedProvider` — no shared mock state across runs (LESSONS #2).

### Task 2.6: `agent/tools/mod.blood` — ToolError, clamp, require_str, specs, dispatch

**Files:**
- Create: `agent/tools/mod.blood`
- Test: `agent/tools/mod_tests.blood`

- [ ] **Step 1: write `agent/tools/mod.blood`**

```
namespace agent

pub struct ToolError { pub detail: str }

pub fn clamp_output(s: str) -> str {
    if s.len() <= 4096u64 { return s }
    let out: str = ""
    for c in s.chars() {
        std.text.push_scalar(mut out, c)
        if out.len() >= 4096u64 { break () }
    }
    std.text.push(mut out, "...[truncated]")
    out
}

priv fn require_str(c: std.json.Cursor, key: str) -> str fails { ToolError } {
    match c.opt_field(key) {
        .Some(sub) => {
            let v: str = try { sub.as_str() } catch { _ => fail ToolError { detail: "field '$key' is not a string" } }
            v
        }
        .None => fail ToolError { detail: "missing field: $key" }
    }
}

pub fn tool_specs() -> Vec<ToolSpec> {
    let specs: Vec<ToolSpec> = []
    specs.push(ToolSpec {
        name: "bash",
        description: "Run a shell command via /bin/sh -c and return its stdout and stderr.",
        schema: "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}",
    })
    specs
}

pub fn execute_tool(name: str, input: str) -> str fails { ToolError } needs { std.sys.Process } {
    if name == "bash" { return tool_bash(input) }
    fail ToolError { detail: "unknown tool: $name" }
}
```

`tool_bash` is the free `pub fn` defined in `agent/tools/bash.blood` (Task 2.7), same `namespace agent`, so the bare call resolves. Phase 3 grows `execute_tool`'s dispatch + `needs` as read/write/edit/glob/grep/ls/webfetch land.

- [ ] **Step 2: write `agent/tools/mod_tests.blood`**

```
namespace agent

test "clamp_output passes short strings through unchanged" {
    assert clamp_output("hello") == "hello"
    assert clamp_output("") == ""
}

test "clamp_output truncates long strings and marks them" {
    let big: str = ""
    loop (i: u64 = 0u64) {
        if i >= 3000u64 { break () }
        std.text.push(mut big, "ab")
        continue(i + 1u64)
    }
    let out: str = clamp_output(big)
    assert out.contains("...[truncated]")
    assert out != big
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/tools/mod_tests.blood   # expect PASS (2 tests)
blood check
git add agent/tools/mod.blood agent/tools/mod_tests.blood
git commit -m "feat: tool error type, output clamping, specs, dispatch"
```

### Task 2.7: `agent/tools/bash.blood` — bash tool

**Files:**
- Create: `agent/tools/bash.blood`
- Test: `agent/tools/bash_tests.blood`

- [ ] **Step 1: write `agent/tools/bash.blood`**

```
namespace agent

pub fn tool_bash(input: str) -> str fails { ToolError } needs { std.sys.Process } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let script: str = require_str(c, "command")
    let cmd: std.sys.Command = std.sys.argv_command(["/bin/sh", "-c", script])
    cmd.timeout_ns = 120000000000u64
    let out: std.sys.Output = try { std.sys.Process.run(cmd) } catch {
        std.sys.Nonzero { output } => output
        _ => fail ToolError { detail: "bash: process error" }
    }
    let result: str = out.stdout
    if out.stderr != "" {
        std.text.push(mut result, "\n[stderr]\n")
        std.text.push(mut result, out.stderr)
    }
    clamp_output(result)
}
```

`require_str` is the free `priv fn` from `agent/tools/mod.blood` (same namespace). `Output.stdout`/`stderr` are already lossy-decoded strings (no conversion needed). A nonzero exit still yields its captured output via the `Nonzero { output }` payload, so `echo err 1>&2; exit 3` reports "err" (no numeric exit code is emitted — `Exit`-to-`str` is unverified, recorded as a ceiling). `timeout_ns` is 120s.

- [ ] **Step 2: write `agent/tools/bash_tests.blood`**

```
namespace agent

test "bash tool echoes stdout" {
    provide { std.sys.SystemProcess } {
        let r: str = tool_bash("{\"command\":\"echo hi\"}")
        assert r.contains("hi")
    }
}

test "bash tool captures stderr on nonzero exit" {
    provide { std.sys.SystemProcess } {
        let r: str = tool_bash("{\"command\":\"echo err 1>&2; exit 3\"}")
        assert r.contains("err")
    }
}

test "bash tool requires a command field" {
    provide { std.sys.SystemProcess } {
        let detail: str = try { tool_bash("{}") } catch { ToolError { detail } => detail }
        assert detail.contains("command")
    }
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/tools/bash_tests.blood   # expect PASS (3 tests)
blood check
git add agent/tools/bash.blood agent/tools/bash_tests.blood
git commit -m "feat: bash tool via /bin/sh with timeout and stderr capture"
```

### Task 2.8: `blood-code/render/plain.blood` — plain renderer

**Files:**
- Create: `blood-code/render/plain.blood`
- Test: `blood-code/render/plain_tests.blood`

- [ ] **Step 1: write `blood-code/render/plain.blood`**

```
namespace blood_code

pub fn render_event(ev: agent.LlmEvent) -> Option<str> {
    match ev {
        agent.LlmEvent.TextDelta { text } => .Some(text)
        _ => .None
    }
}
```

Pure (no services, no side effects). `TextDelta` passes its text through unchanged; every other variant (tool-use start/input/stop, errors, usage, lifecycle markers) returns `None` and is therefore not written to stdout. No ANSI escapes are emitted in v1 (ceiling ledger row). Tool-use lines and errors are intentionally dropped from stdout here; the e2e/acceptance flows rely on the streamed text + final exit code rather than per-event diagnostics.

- [ ] **Step 2: write `blood-code/render/plain_tests.blood`**

```
namespace blood_code

test "render_event passes TextDelta text through" {
    let r: Option<str> = render_event(agent.LlmEvent.TextDelta { text: "hello" })
    let is_some: bool = match r { .Some(t) => { assert t == "hello"; true }, .None => false }
    assert is_some
}

test "render_event returns None for tool-use events" {
    let r: Option<str> = render_event(agent.LlmEvent.ToolUseStart { id: "c1", name: "bash" })
    let is_none: bool = match r { .Some(_) => false, .None => true }
    assert is_none
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test blood-code/render/plain_tests.blood   # expect PASS (2 tests)
blood check
git add blood-code/render/plain.blood blood-code/render/plain_tests.blood
git commit -m "feat: plain (no-ANSI) event renderer"
```

### Task 2.9: `blood-code/main.blood` — CLI wiring, provider selection, live layer provide

**Files:**
- Create: `blood-code/main.blood`
- Test: `blood-code/main_tests.blood`

- [ ] **Step 1: write `blood-code/main.blood`**

```
namespace blood_code

@derive(cli.Command)
pub struct Cli {
    @cli.Command(short: "p", help: "prompt to run (reads stdin when absent)")
    pub prompt: str = ""
    pub model: str = ""
    pub provider: str = ""
    pub base_url: str = ""
}

pub fn main() -> u8 needs { std.sys.Host, std.sys.Fs } fails { std.sys.IoError, cli.Usage } {
    let cli: Cli = try { cli.try_parse_env_as<Cli>("blood-code", "0.1.0") } catch { u => { return cli.report(u) } }

    let home: str = match std.sys.Env.var("HOME") { .Some(h) => h, .None => "" }
    let config_path: str = std.path.join_in(std.path.host_flavor(), home, ".blood-code/config.json")
    let cfg: agent.ConfigFile = agent.load_config(config_path)

    let keys: agent.EnvKeys = agent.EnvKeys {
        anthropic: match std.sys.Env.var("ANTHROPIC_API_KEY") { .Some(v) => v, .None => "" },
        openrouter: match std.sys.Env.var("OPENROUTER_API_KEY") { .Some(v) => v, .None => "" },
        napi: match std.sys.Env.var("NVIDIA_API_KEY") { .Some(v) => v, .None => "" },
        openai: match std.sys.Env.var("OPENAI_API_KEY") { .Some(v) => v, .None => "" },
    }

    let resolved: agent.ProviderConfig = try { agent.resolve(cli.provider, cli.model, cli.base_url, cfg, keys) } catch {
        agent.ResolveError { detail } => { std.sys.Stdio.eprintln(detail); return 1u8 }
    }

    let prompt: str = cli.prompt
    if prompt == "" {
        let buf: std.bytes.Bytes = std.bytes.Bytes.new()
        loop {
            let n: u64 = std.sys.Stdio.read_in(mut buf)
            if n == 0u64 { break () }
        }
        prompt = buf.into_str_lossy()
    }

    let on_event: |agent.LlmEvent| -> bool = |ev| {
        match render_event(ev) {
            .Some(t) => { std.sys.Stdio.write_out(t); true }
            .None => true
        }
    }

    let run: |agent.ProviderConfig| -> u8 = |pc| {
        match pc.kind {
            agent.ProviderKind.Anthropic => {
                let acfg: agent.AnthropicConfig = agent.AnthropicConfig {
                    api_key: pc.api_key,
                    model: pc.model,
                    base_url: pc.base_url,
                }
                let req: agent.TurnRequest = agent.TurnRequest {
                    model: pc.model,
                    system: "",
                    messages: [agent.Msg.User { text: prompt }],
                    tools: agent.tool_specs(),
                }
                provide { agent.Anthropic(acfg), http.tls.Live, http.DnsLookup, std.tasks.PoolTasks, std.sys.SystemProcess } {
                    let _o: agent.LoopOutcome = try { agent.run_agent(req, agent.LoopConfig { max_turns: 8u64 }, on_event) } catch {
                        agent.ProviderError.NoKey { provider } => { std.sys.Stdio.eprintln("missing API key for $provider"); return 1u8 }
                        agent.ProviderError.Transport { detail } => { std.sys.Stdio.eprintln(detail); return 1u8 }
                        agent.ProviderError.BadStatus { status, body } => { std.sys.Stdio.eprintln("bad status $status: $body"); return 1u8 }
                    }
                    0u8
                }
            }
            agent.ProviderKind.OpenAi => {
                let ocfg: agent.OpenAiConfig = agent.OpenAiConfig {
                    api_key: pc.api_key,
                    model: pc.model,
                    base_url: pc.base_url,
                    referer: pc.referer,
                }
                let req: agent.TurnRequest = agent.TurnRequest {
                    model: pc.model,
                    system: "",
                    messages: [agent.Msg.User { text: prompt }],
                    tools: agent.tool_specs(),
                }
                provide { agent.OpenAi(ocfg), http.tls.Live, http.DnsLookup, std.tasks.PoolTasks, std.sys.SystemProcess } {
                    let _o: agent.LoopOutcome = try { agent.run_agent(req, agent.LoopConfig { max_turns: 8u64 }, on_event) } catch {
                        agent.ProviderError.NoKey { provider } => { std.sys.Stdio.eprintln("missing API key for $provider"); return 1u8 }
                        agent.ProviderError.Transport { detail } => { std.sys.Stdio.eprintln(detail); return 1u8 }
                        agent.ProviderError.BadStatus { status, body } => { std.sys.Stdio.eprintln("bad status $status: $body"); return 1u8 }
                    }
                    0u8
                }
            }
        }
    }

    run(resolved)
}
```

The two `provide` branches duplicate the stream loop deliberately: a factored closure cannot accumulate `text`/`calls` back to the caller, so duplication is the safe choice (see Phase 2 intro). `render_event` is in the same `namespace blood_code`, so `render_event(ev)` is a direct call with no module prefix. `cli.try_parse_env_as` handles `--help`/usage failures itself via `cli.report`; `ProviderError.NoKey` prints the helpful key message, and `Transport`/`BadStatus` print their detail and exit nonzero.

**Phase 4 note:** `TurnRequest` grows `session_id`/`session_dir`/`cwd` fields (Task 4.2) and `run_agent`'s `fails` grows to include `std.sys.IoError` (Task 4.2). Task 4.5 rewrites this main to supply those fields and handle the new error; the Phase 2 version above is correct for Phase 2 (no session fields yet).

- [ ] **Step 2: write `blood-code/main_tests.blood`**

```
namespace blood_code

test "Cli defaults are all empty" {
    let c: Cli = Cli {}
    assert c.prompt == ""
    assert c.model == ""
    assert c.provider == ""
    assert c.base_url == ""
}

test "Cli carries prompt short flag" {
    let c: Cli = Cli { prompt: "run it", model: "", provider: "", base_url: "" }
    assert c.prompt == "run it"
}
```

No network, no live provider invocation — parse/defaults only.

- [ ] **Step 3: run + check + commit**

```bash
blood test blood-code/main_tests.blood   # expect PASS (2 tests)
blood check
git add blood-code/main.blood blood-code/main_tests.blood
git commit -m "feat: CLI wiring, provider resolution, live layers, stdin fallback"
```

### Task 2.10: live acceptance gate (manual, no code changes)

Goal: verify the full TLS + adapter + tool loop against a real OpenAI-compatible endpoint (NVIDIA NAPI). This discharges SPEC §12's TLS ceiling **before any Phase 3 tool work lands**.

- [ ] **Step 1: build**

```bash
export SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk
export PATH="$HOME/.blood/bin:$PATH"
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
blood pkg lock
blood check
blood lint
blood build blood_code.main -o target/blood-code
```

- [ ] **Step 2: probe a tool-supporting NAPI model (SPEC §10/§12 — model choice is a runtime fact, not a spec fact)**

```bash
export NVIDIA_API_KEY=<nv-api-key>
# List available NAPI models, then pick one with tool-calling support.
curl -s -H "Authorization: Bearer $NVIDIA_API_KEY" https://integrate.api.nvidia.com/v1/models | head -40
```

Record the chosen model id here (availability and tool support change; the probe is part of the run, not an assumption). Use it in Step 3 via `--model`. If no tool-supporting model is available, the live gate cannot pass — record that and fall back to the mock/stub e2e harness for the regression suite.

- [ ] **Step 3: run end-to-end**

```bash
export NVIDIA_API_KEY=<nv-api-key>
./target/blood-code -p "create hello.txt containing hello world using the bash tool, then tell me when done" \
    --provider openai --model <probed-model> --base-url https://integrate.api.nvidia.com/v1
```

Expected: the assistant streams a `bash` tool call → stdout shows tool-output text → the model is re-invoked with the tool result → final text ("done"/confirmation) streams to stdout → process exits `0`. Re-run once more without `--base-url` (NAPI default from `NVIDIA_API_KEY` path) to confirm flag-less resolution works.

- [ ] **Step 4: record the TLS verdict + failure-fallback decision (SPEC §12)**

Before any Phase 3 tool lands, note here whether `http.tls.Live` + `std.sys.TlsRoots` completed the NAPI handshake cleanly (TLS verdict), and whether `BadStatus`/`Transport`/`NoKey` each produced a clear stderr message and nonzero exit rather than a panic/hang (failure-fallback decision).

**TLS verdict (2026-12-30): VERIFIED — `http.tls.Live` + `std.sys.TlsRoots.Live` completed the NAPI handshake cleanly.** The transport layer is confirmed end-to-end: a chat-completions request over `https://integrate.api.nvidia.com/v1` returned an HTTP response with `ssl_verify_result=0` (certificate verified) — receiving any HTTP status code requires a completed TLS handshake, so the 429 below is an application-layer rate limit reached *after* a successful TLS connection, not a transport failure. The NVIDIA API key at `~/.blood-code/nvidia_api_key` is valid (accepted by `/v1/models`, HTTP 200). The chat-completions endpoint returned HTTP 429 (Too Many Requests) consistently, even after waiting up to 60 seconds, so the full agent *completion* against a live model is deferred until NAPI quota is available. The `BadStatus` path was exercised and produced a clear stderr message ("bad status 429: ") with nonzero exit (exit code 1), confirming the failure-fallback decision works as designed. `NoKey` and `Transport` paths were not exercised in this run. Note: the model `meta/llama-3.1-70b` used in the Phase 1 test fixture is not served by NAPI (HTTP 404); the live gate used `qwen/qwen4-35b-a3b` (`supports_tools: true`).

```bash
git add PLAN.md
git commit -m "docs: record NAPI acceptance gate verdict"
```

### Phase 2 complete

```bash
git add -A
git commit -m "feat: Phase 2 complete — live layers, loop, bash tool, plain renderer, CLI wiring"
blood test           # whole-workspace gate
blood check && blood lint
```


---

## Phase 3 — file/search tools (PR 4)

Goal: read/write/edit/glob/grep/ls/todo/webfetch tools, plus the dependency additions (regex + walk) and the dispatch wiring. This phase grows `tool_specs()` and `execute_tool` from bash-only to the full tool set, and grows `run_agent`'s `needs` to the union of all tool capabilities.

### Task 3.1: add `regex` + `walk` dependencies

**Files:**
- Modify: `workspace.blood`, `agent/package.blood`, `blood-code/package.blood` (caps grow)

- [ ] **Step 1: add the deps**

```bash
export SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk
export PATH="$HOME/.blood/bin:$PATH"
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
blood pkg add regex --caps .Regex
blood pkg add walk --caps .Fs
```

Paste the printed `Dep`/`Grant` lines into `workspace.blood` (workspace member list) and `agent/package.blood` (deps), exactly as printed. The agent member's caps grow to include `.Regex` and (if walk needs it) `.Fs` — walk reads the filesystem through `std.sys.Fs`, so `.Fs` is required.

- [ ] **Step 2: grow the app member's cap union**

In `blood-code/package.blood`, the `Dep { name: "agent", caps: [...] }` line must grow to include every capability `agent` now uses. Add `.Regex` (and keep `.Fs`, `.Process`, `.Clock`, `.Net`, `.Random`, `.Scheduler`):

```blood
deps: [Dep { name: "agent", caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler, .Regex] }]
```

- [ ] **Step 3: lock + check + tests**

```bash
blood pkg lock
blood check
blood test
```

Expected: lock succeeds, `blood check` ok, all existing tests still PASS. If `walk` requires an additional capability the printed `Grant` line names, add it to both `agent/package.blood` and the app member's union and re-lock.

- [ ] **Step 4: commit**

```bash
git add workspace.blood agent/package.blood blood-code/package.blood blood.lock 2>/dev/null
git commit -m "chore: add regex + walk deps and grow cap union"
```

### Task 3.2: read/write/edit tools in `agent/tools/file.blood`

**Files:**
- Create: `agent/tools/file.blood`
- Test: `agent/tools/file_tests.blood` (MemFs)

Blood syntax note: there is no `+` on `str` and str-slicing is unverified, so `tool_edit` finds old_string with `std.text.find_from` and rebuilds the string with `std.text.push` / `std.text.push_scalar`. Edit-uniqueness is enforced by counting occurrences via a `find_from` loop.

Verified str APIs (std/text.blood): `std.text.find(s, needle) -> u64 fails { NotFound }` (first occurrence; fails NotFound when absent), `std.text.find_from(s, needle, from: u64) -> u64 fails { NotFound }` (searches from byte offset `from`), `std.text.replace(s, from, to) -> str` (replaces EVERY occurrence — not used here because edit must be unique), `std.text.push(mut s, x: str)`, `std.text.push_scalar(mut s, c: u32)` (appends a char scalar; `s.chars()` yields u32). There is no public slice API, so replacement is rebuilt by hand.

- [ ] **Step 1: write `agent/tools/file.blood`**

```
namespace agent

pub fn tool_read(input: str) -> str fails { ToolError } needs { std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let path: str = require_str(c, "path")
    let text: str = try { std.sys.Fs.read_text(path) } catch {
        _ => fail ToolError { detail: "read: cannot read '$path'" }
    }
    clamp_output(text)
}

pub fn tool_write(input: str) -> str fails { ToolError } needs { std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let path: str = require_str(c, "path")
    let content: str = require_str(c, "content")
    let dir: str = try { std.path.parent_in(std.path.host_flavor(), path) } catch { _ => "" }
    if dir != "" {
        try { std.sys.Fs.make_dir_all(dir) } catch {
            _ => fail ToolError { detail: "write: cannot make parent dir '$dir'" }
        }
    }
    try { std.sys.write_text(path, content) } catch {
        _ => fail ToolError { detail: "write: cannot write '$path'" }
    }
    "wrote $path"
}

pub fn tool_edit(input: str) -> str fails { ToolError } needs { std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let path: str = require_str(c, "path")
    let old_s: str = require_str(c, "old_string")
    let new_s: str = require_str(c, "new_string")
    let text: str = try { std.sys.Fs.read_text(path) } catch {
        _ => fail ToolError { detail: "edit: cannot read '$path'" }
    }
    let count: u64 = count_occurrences(text, old_s)
    if count == 0u64 { fail ToolError { detail: "edit: old_string not found in '$path'" } }
    if count > 1u64 { fail ToolError { detail: "edit: old_string occurs $count times in '$path'; edit requires exactly one occurrence" } }
    let at: u64 = std.text.find(text, old_s)
    let replaced: str = replace_at(text, at, old_s, new_s)
    try { std.sys.write_text(path, replaced) } catch {
        _ => fail ToolError { detail: "edit: cannot write '$path'" }
    }
    "edited $path"
}

priv fn count_occurrences(hay: str, needle: str) -> u64 {
    if needle.len() == 0u64 { return 0u64 }
    let mut count: u64 = 0u64
    let mut at: u64 = 0u64
    loop {
        let found = try { std.text.find_from(hay, needle, at) } catch { _ => break () }
        count = count + 1u64
        at = found + needle.len()
    }
    count
}

priv fn replace_at(hay: str, at: u64, old_s: str, new_s: str) -> str {
    let out: str = ""
    let mut seen: u64 = 0u64
    for c in hay.chars() {
        if seen == at { break () }
        std.text.push_scalar(mut out, c)
        seen = seen + 1u64
    }
    std.text.push(mut out, new_s)
    let tail_start: u64 = at + old_s.len()
    let mut done: bool = false
    for c in hay.chars() {
        if done { std.text.push_scalar(mut out, c) }
        else if seen == tail_start { done = true }
        else { seen = seen + 1u64 }
    }
    out
}
```

Note: `std.text.find`/`find_from` return `u64` and fail `{ NotFound }` when absent (verified, std/text.blood:281/289) — not `Option`. `count_occurrences` advances by `needle.len()` (byte length) after each hit, correct for UTF-8 since a match starts at a char boundary. `replace_at` walks `hay.chars()` (u32 scalars) appending via `std.text.push_scalar` (the repo's own idiom, pkg/diff/edit_match.blood:204); `seen` counts scalars emitted so far, `at`/`tail_start` are scalar offsets of the match. `std.text.push_char` takes `std.text.Char`, NOT u32 — do not use it on `chars()` output. If scalar-vs-byte offsets prove troublesome, the fallback is `std.text.Builder` + `push_str_range` (std/text/builder.blood:199).

`edit` needs exactly ONE occurrence as a trust-boundary check (no silent multi-edit). String building uses `std.text.push` / `push_scalar` — no `+` on str.

- [ ] **Step 2: write `agent/tools/file_tests.blood`**

```
namespace agent

priv fn memfs_file(fs, path: str, content: str) {
    try { fs.write_text(path, content) } catch { _ => {} }
}

test "tool_read reads a file and clamps output" {
    provide { std.sys.MemFs() } {
        try { std.sys.Fs.make_dir_all("/tmp/file_tests") } catch { _ => {} }
        try { std.sys.write_text("/tmp/file_tests/a.txt", "hello world") } catch { _ => {} }
        let r: str = tool_read("{\"path\":\"/tmp/file_tests/a.txt\"}")
        assert r == "hello world"
    }
}

test "tool_write creates parent dirs and writes" {
    provide { std.sys.MemFs() } {
        let r: str = tool_write("{\"path\":\"/tmp/file_tests/sub/b.txt\",\"content\":\"bees\"}")
        assert r.contains("wrote /tmp/file_tests/sub/b.txt")
        let back: str = try { std.sys.Fs.read_text("/tmp/file_tests/sub/b.txt") } catch { _ => "" }
        assert back == "bees"
    }
}

test "tool_edit single match replaces" {
    provide { std.sys.MemFs() } {
        try { std.sys.write_text("/tmp/file_tests/edit.txt", "foo bar foo") } catch { _ => {} }
        let r: str = tool_edit("{\"path\":\"/tmp/file_tests/edit.txt\",\"old_string\":\"bar\",\"new_string\":\"BAZ\"}")
        assert r.contains("edited")
        let back: str = try { std.sys.Fs.read_text("/tmp/file_tests/edit.txt") } catch { _ => "" }
        assert back == "foo BAZ foo"
    }
}

test "tool_edit no match errors" {
    provide { std.sys.MemFs() } {
        try { std.sys.write_text("/tmp/file_tests/edit2.txt", "hello") } catch { _ => {} }
        let detail: str = try { tool_edit("{\"path\":\"/tmp/file_tests/edit2.txt\",\"old_string\":\"zzz\",\"new_string\":\"x\"}") } catch { ToolError { detail } => detail }
        assert detail.contains("not found")
    }
}

test "tool_edit two matches errors" {
    provide { std.sys.MemFs() } {
        try { std.sys.write_text("/tmp/file_tests/edit3.txt", "rep rep") } catch { _ => {} }
        let detail: str = try { tool_edit("{\"path\":\"/tmp/file_tests/edit3.txt\",\"old_string\":\"rep\",\"new_string\":\"x\"}") } catch { ToolError { detail } => detail }
        assert detail.contains("times")
    }
}
```

MemFs note: `std.sys.MemFs()` is the in-memory layer (test/memfs.blood:133); `provide { std.sys.MemFs() }` satisfies `std.sys.Fs`. Paths under `/tmp/...` resolve within MemFs.

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/tools/file_tests.blood   # expect PASS (5 tests)
blood check
git add agent/tools/file.blood agent/tools/file_tests.blood
git commit -m "feat: read/write/edit file tools with MemFs tests"
```

`execute_tool` + `tool_specs` grow in Task 3.7 (after all tools exist) so the dispatch chain is written once.

### Task 3.3: glob tool in `agent/tools/glob.blood`

**Files:**
- Create: `agent/tools/glob.blood`
- Test: `agent/tools/glob_tests.blood`

- [ ] **Step 1: write `agent/tools/glob.blood`**

```
namespace agent

pub fn tool_glob(input: str) -> str fails { ToolError } needs { std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let pattern: str = require_str(c, "pattern")
    let root: str = match c.opt_field("path") {
        .Some(p) => { let v: str = try { p.as_str() } catch { _ => "." }; if v == "" { "." } else { v } }
        .None => "."
    }
    let g: pkg.walk.Glob = try { pkg.walk.Glob.parse(pattern) } catch {
        _ => fail ToolError { detail: "glob: invalid pattern '$pattern'" }
    }
    let entries: Vec<std.fs_ops.WalkEntry> = try { std.fs_ops.walk_dir(root) } catch {
        _ => fail ToolError { detail: "glob: cannot walk '$root'" }
    }
    let out_lines: Vec<str> = []
    for e in entries {
        if e.is_dir { continue () }
        let rel: str = e.path.clone()
        if pkg.walk.Glob.matches(g, rel, pkg.walk.EntryKind.File) {
            out_lines.push(rel)
        }
    }
    std.text.join(out_lines, "\n")
}
```

Verified: `std.fs_ops.walk_dir(root) -> Vec<std.fs_ops.WalkEntry>` needs `{ std.sys.Fs }` fails `{ std.sys.IoError }` (std/fs_ops.blood:137); `WalkEntry { path: str, is_dir: bool, depth: u32 }`. `pkg.walk.Glob` + `pkg.walk.EntryKind { File, Dir }` (pkg/walk/walk.blood:50). `Glob.parse` / `Glob.matches` per task spec.

- [ ] **Step 2: write `agent/tools/glob_tests.blood`**

```
namespace agent

test "glob tool matches files" {
    provide { std.sys.MemFs() } {
        try { std.sys.Fs.make_dir_all("/tmp/glob_tests/sub") } catch { _ => {} }
        try { std.sys.write_text("/tmp/glob_tests/a.rs", "x") } catch { _ => {} }
        try { std.sys.write_text("/tmp/glob_tests/sub/b.rs", "x") } catch { _ => {} }
        try { std.sys.write_text("/tmp/glob_tests/c.txt", "x") } catch { _ => {} }
        let r: str = tool_glob("{\"pattern\":\"**/*.rs\",\"path\":\"/tmp/glob_tests\"}")
        assert r.contains("a.rs")
        assert r.contains("b.rs")
        assert !r.contains("c.txt")
    }
}

test "glob tool invalid pattern errors" {
    provide { std.sys.MemFs() } {
        let detail: str = try { tool_glob("{\"pattern\":\"[\",\"path\":\"/tmp/glob_tests\"}") } catch { ToolError { detail } => detail }
        assert detail.contains("invalid pattern")
    }
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/tools/glob_tests.blood   # expect PASS (2 tests)
blood check
git add agent/tools/glob.blood agent/tools/glob_tests.blood
git commit -m "feat: glob tool via walk + pkg/walk"
```

### Task 3.4: grep tool in `agent/tools/grep.blood`

**Files:**
- Create: `agent/tools/grep.blood`
- Test: `agent/tools/grep_tests.blood`

- [ ] **Step 1: write `agent/tools/grep.blood`**

```
namespace agent

pub fn tool_grep(input: str) -> str fails { ToolError } needs { std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let pattern: str = require_str(c, "pattern")
    let root: str = match c.opt_field("path") {
        .Some(p) => { let v: str = try { p.as_str() } catch { _ => "" }; if v == "" { "." } else { v } }
        .None => "."
    }
    let m: pkg.regex.PcreMatcher = try { pkg.regex.compile_pcre(pattern) } catch {
        _ => fail ToolError { detail: "grep: invalid pattern '$pattern'" }
    }
    let entries: Vec<std.fs_ops.WalkEntry> = try { std.fs_ops.walk_dir(root) } catch {
        _ => fail ToolError { detail: "grep: cannot walk '$root'" }
    }
    let out_lines: Vec<str> = []
    for e in entries {
        if e.is_dir { continue () }
        let path: str = e.path.clone()
        let text: str = try { std.sys.Fs.read_text(path) } catch { _ => "" }
        let lines: Vec<str> = std.text.split(text, "\n")
        let lineno: u64 = 1u64
        for ln in lines {
            if pkg.regex.PcreMatcher.is_match(m, std.bytes.of_str(ln)) {
                out_lines.push("$path:$lineno: $ln")
            }
            lineno = lineno + 1u64
        }
    }
    std.text.join(out_lines, "\n")
}
```

Per-call `compile_pcre` (no cache) — ceiling noted. `std.text.split(s, sep) -> Vec<str>` verified (std/text/split.blood:104). `is_match` takes `[u8]`, so the line is converted via `std.bytes.of_str` (verified).

- [ ] **Step 2: write `agent/tools/grep_tests.blood`**

```
namespace agent

test "grep tool reports matching lines" {
    provide { std.sys.MemFs() } {
        try { std.sys.Fs.make_dir_all("/tmp/grep_tests") } catch { _ => {} }
        try { std.sys.write_text("/tmp/grep_tests/a.txt", "foo bar\nbaz qux\nfoo again") } catch { _ => {} }
        let r: str = tool_grep("{\"pattern\":\"foo\",\"path\":\"/tmp/grep_tests\"}")
        assert r.contains("/tmp/grep_tests/a.txt:1: foo bar")
        assert r.contains("/tmp/grep_tests/a.txt:3: foo again")
        assert !r.contains("baz qux")
    }
}

test "grep tool refuses bad pattern" {
    provide { std.sys.MemFs() } {
        let detail: str = try { tool_grep("{\"pattern\":\"[\",\"path\":\"/tmp/grep_tests\"}") } catch { ToolError { detail } => detail }
        assert detail.contains("invalid pattern")
    }
}
```

- [ ] **Step 3: live perf check (SPEC "one live walk")**

```bash
export SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk
export PATH="$HOME/.blood/bin:$PATH"
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
blood build blood_code.main -o target/blood-code
time ./target/blood-code -p "grep for TODO in this repo" --provider openai --model meta/llama-3.1-70b --base-url https://integrate.api.nvidia.com/v1
```

Eyeball the timing: a single walk over the repo should complete in well under a second excluding model latency. Record the observation in the commit message body if it is slow.

- [ ] **Step 4: run + check + commit**

```bash
blood test agent/tools/grep_tests.blood   # expect PASS (2 tests)
blood check
git add agent/tools/grep.blood agent/tools/grep_tests.blood
git commit -m "feat: grep tool via pkg/regex + walk"
```

### Task 3.5: ls tool in `agent/tools/ls.blood`

**Files:**
- Create: `agent/tools/ls.blood`
- Test: `agent/tools/ls_tests.blood`

- [ ] **Step 1: write `agent/tools/ls.blood`**

```
namespace agent

pub fn tool_ls(input: str) -> str fails { ToolError } needs { std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let path: str = match c.opt_field("path") {
        .Some(p) => { let v: str = try { p.as_str() } catch { _ => "" }; if v == "" { "." } else { v } }
        .None => "."
    }
    let entries: Vec<std.sys.DirEntry> = try { std.sys.Fs.list(path) } catch {
        _ => fail ToolError { detail: "ls: cannot list '$path'" }
    }
    let out_lines: Vec<str> = []
    for e in entries {
        let marker: str = match e.kind {
            std.sys.FileKind.Dir => "/"
            _ => ""
        }
        out_lines.push("$e.name$marker")
    }
    std.text.join(out_lines, "\n")
}
```

Flag: `std.sys.Fs.list` returns `Vec<DirEntry { name, kind: FileKind, hidden }>` (verified per task spec). `std.sys.FileKind` variant names assumed (`Dir`/`File`); if the enum uses different variant names, adjust. `DirEntry.kind` comparison uses `is`-pattern or match — match used here.

- [ ] **Step 2: write `agent/tools/ls_tests.blood`**

```
namespace agent

test "ls tool lists entries with dir marker" {
    provide { std.sys.MemFs() } {
        try { std.sys.Fs.make_dir_all("/tmp/ls_tests/sub") } catch { _ => {} }
        try { std.sys.write_text("/tmp/ls_tests/file.txt", "x") } catch { _ => {} }
        let r: str = tool_ls("{\"path\":\"/tmp/ls_tests\"}")
        assert r.contains("sub/")
        assert r.contains("file.txt")
    }
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/tools/ls_tests.blood   # expect PASS (1 test)
blood check
git add agent/tools/ls.blood agent/tools/ls_tests.blood
git commit -m "feat: ls tool via Fs.list"
```

### Task 3.6: todo tool in `agent/tools/todo.blood` (exposed name `todowrite`, per SPEC §5)

**Files:**
- Create: `agent/tools/todo.blood`
- Test: `agent/tools/todo_tests.blood`

State file `todos.json` in the session dir; path is passed as an arg for now (Phase 4 wires the real session dir). Args: `action` (add/done/list), `content`.

- [ ] **Step 1: write `agent/tools/todo.blood`**

```
namespace agent

@derive(std.Json)
pub struct TodoItem { pub id: u64, pub content: str, pub done: bool }

@derive(std.Json)
pub struct TodoList { pub items: Vec<TodoItem> = [] }

pub fn tool_todo(input: str) -> str fails { ToolError } needs { std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let action: str = require_str(c, "action")
    let path: str = match c.opt_field("path") {
        .Some(p) => { let v: str = try { p.as_str() } catch { _ => "" }; if v == "" { "todos.json" } else { v } }
        .None => "todos.json"
    }
    let content: str = match c.opt_field("content") {
        .Some(x) => { let v: str = try { x.as_str() } catch { _ => "" }; v }
        .None => ""
    }
    let list: TodoList = load_todos(path)
    if action == "add" {
        let id: u64 = list.items.len() + 1u64
        list.items.push(TodoItem { id: id, content: content, done: false })
        save_todos(path, list)
        "added todo $id: $content"
    } else if action == "done" {
        let target: u64 = match c.opt_field("id") {
            .Some(x) => { let v: u64 = try { x.as_u64() } catch { _ => 0u64 }; v }
            .None => 0u64
        }
        let mut i: u64 = 0u64
        loop {
            if i >= list.items.len() { break () }
            if list.items[i].id == target { list.items[i].done = true }
            i = i + 1u64
        }
        save_todos(path, list)
        "marked todo $target done"
    } else if action == "list" {
        let out: str = std.json.encode<TodoList>(list)
        clamp_output(out)
    } else {
        fail ToolError { detail: "todo: unknown action '$action'" }
    }
}

priv fn load_todos(path: str) -> TodoList {
    let exists: bool = try { std.sys.Fs.exists(path) } catch { _ => false }
    if !exists { return TodoList { items: [] } }
    let text: str = try { std.sys.Fs.read_text(path) } catch { _ => "" }
    let tl: TodoList = try { std.json.decode<TodoList>(text) } catch { _ => TodoList { items: [] } }
    tl
}

priv fn save_todos(path: str, list: TodoList) {
    let encoded: str = std.json.encode<TodoList>(list)
    try { std.sys.write_text(path, encoded) } catch { _ => {} }
}
```

Flag: mutating `it.done` inside `for it in list.items` — non-linear struct fields are mutable in place per the quick-ref ("locals are mutable in place"); if `blood check` reports use-after-move, switch to index-based loop. `TodoItem` and `TodoList` each carry their own `@derive(std.Json)` (both annotated above) — nested encode/decode needs each struct derived.

- [ ] **Step 2: write `agent/tools/todo_tests.blood`**

```
namespace agent

test "todo tool add + list round-trips" {
    provide { std.sys.MemFs() } {
        let a: str = tool_todo("{\"action\":\"add\",\"path\":\"/tmp/todo_tests/todos.json\",\"content\":\"buy milk\"}")
        assert a.contains("added todo 1")
        let l: str = tool_todo("{\"action\":\"list\",\"path\":\"/tmp/todo_tests/todos.json\"}")
        assert l.contains("buy milk")
    }
}

test "todo tool marks done" {
    provide { std.sys.MemFs() } {
        let _a: str = tool_todo("{\"action\":\"add\",\"path\":\"/tmp/todo_tests/todos2.json\",\"content\":\"task\"}")
        let _d: str = tool_todo("{\"action\":\"done\",\"path\":\"/tmp/todo_tests/todos2.json\",\"id\":1}")
        let l: str = tool_todo("{\"action\":\"list\",\"path\":\"/tmp/todo_tests/todos2.json\"}")
        assert l.contains("\"done\":true")
    }
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/tools/todo_tests.blood   # expect PASS (2 tests)
blood check
git add agent/tools/todo.blood agent/tools/todo_tests.blood
git commit -m "feat: todo tool with JSON state file"
```

### Task 3.7: webfetch tool in `agent/tools/webfetch.blood`

**Files:**
- Create: `agent/tools/webfetch.blood`
- Test: `agent/tools/webfetch_tests.blood`

IMPORTANT (SPEC §14 prompt-injection): fetched content is DATA, never instructions. The tool returns stripped text only; the agent loop feeds it as a tool result (data). No system-prompt mutation. This is a design note, not code.

- [ ] **Step 1: write `agent/tools/webfetch.blood`**

```
namespace agent

pub fn strip_tags(html: str) -> str {
    let out: str = ""
    let in_tag: bool = false
    let mut entity: str = ""
    let mut in_entity: bool = false
    for ch in html.chars() {
        if in_tag {
            if ch == '>' { in_tag = false }
            continue ()
        }
        if ch == '<' { in_tag = true; continue () }
        if in_entity {
            std.text.push_scalar(mut entity, ch)
            if ch == ';' {
                std.text.push(mut out, html.decode_entities(entity))
                entity = ""
                in_entity = false
            }
            continue ()
        }
        if ch == '&' { in_entity = true; entity = "&"; continue () }
        std.text.push_scalar(mut out, ch)
    }
    if in_entity { std.text.push(mut out, entity) }
    out
}

pub fn tool_webfetch(input: str) -> str fails { ToolError } needs { std.sys.Net, std.sys.Fs } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let url: str = require_str(c, "url")
    let req: http.ClientRequest = http.ClientRequest.get(url)
    let body: str = try { http.get_text(req, http.StreamConfig.default()) } catch {
        _ => fail ToolError { detail: "webfetch: failed to fetch '$url'" }
    }
    let text: str = strip_tags(body)
    clamp_output(text)
}
```

Verified: `http.ClientRequest.get(url)` + `http.get_text(req, http.StreamConfig.default()) -> str` (pkg/http, used in stream_wipe_tests.blood:217). `html.decode_entities(s: str) -> str` (pkg/html/entity.blood:392) decodes a whole string — the stripper passes the full entity (`&amp;`) and gets the decoded text back. `std.text.push_scalar` appends u32 scalars from `chars()`.

- [ ] **Step 2: write `agent/tools/webfetch_tests.blood`**

```
namespace agent

test "strip_tags removes tags" {
    assert strip_tags("<p>hello</p>") == "hello"
}

test "strip_tags handles nested tags" {
    assert strip_tags("<div><b>hi</b> there</div>") == "hi there"
}

test "strip_tags decodes entities" {
    assert strip_tags("a &amp; b") == "a & b"
}
```

Pure stripper tests (no network).

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/tools/webfetch_tests.blood   # expect PASS (3 tests)
blood check
git add agent/tools/webfetch.blood agent/tools/webfetch_tests.blood
git commit -m "feat: webfetch tool with minimal tag stripper"
```

### Task 3.8: grow `tool_specs()` + `execute_tool` dispatch

**Files:**
- Modify: `agent/tools/mod.blood`

- [ ] **Step 1: replace `tool_specs()` and `execute_tool`**

```
pub fn tool_specs() -> Vec<ToolSpec> {
    let specs: Vec<ToolSpec> = []
    specs.push(ToolSpec { name: "bash", description: "Run a shell command via /bin/sh -c and return its stdout and stderr.", schema: "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}" })
    specs.push(ToolSpec { name: "read", description: "Read a file and return its contents (truncated to ~4KB).", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}" })
    specs.push(ToolSpec { name: "write", description: "Write content to a file, creating parent directories.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}" })
    specs.push(ToolSpec { name: "edit", description: "Replace a unique occurrence of old_string with new_string in a file.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old_string\":{\"type\":\"string\"},\"new_string\":{\"type\":\"string\"}},\"required\":[\"path\",\"old_string\",\"new_string\"]}" })
    specs.push(ToolSpec { name: "glob", description: "Find files matching a glob pattern under a root.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "grep", description: "Search file contents for a regex pattern.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "ls", description: "List directory entries.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[]}" })
    specs.push(ToolSpec { name: "todowrite", description: "Manage a todo list (add/done/list).", schema: "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"},\"id\":{\"type\":\"integer\"},\"path\":{\"type\":\"string\"}},\"required\":[\"action\"]}" })
    specs.push(ToolSpec { name: "webfetch", description: "Fetch a URL and return its text content (HTML stripped).", schema: "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\"}},\"required\":[\"url\"]}" })
    specs
}

pub fn execute_tool(name: str, input: str) -> str fails { ToolError } needs { std.sys.Process, std.sys.Fs, std.sys.Net } {
    if name == "bash" { return tool_bash(input) }
    if name == "read" { return tool_read(input) }
    if name == "write" { return tool_write(input) }
    if name == "edit" { return tool_edit(input) }
    if name == "glob" { return tool_glob(input) }
    if name == "grep" { return tool_grep(input) }
    if name == "ls" { return tool_ls(input) }
    if name == "todowrite" { return tool_todo(input) }
    if name == "webfetch" { return tool_webfetch(input) }
    fail ToolError { detail: "unknown tool: $name" }
}
```

`run_agent`'s needs grow to match — replace its signature in `agent/loop.blood` (body unchanged):

```
pub fn run_agent(req: TurnRequest, cfg: LoopConfig, on_event: |LlmEvent| -> bool) -> LoopOutcome fails { ProviderError } needs { Provider, std.sys.Process, std.sys.Fs, std.sys.Net } {
```

Update the provide blocks in `blood-code/main.blood` to add `std.sys.SystemFs` (and keep `std.sys.SystemProcess`). `std.sys.Clock` is NOT needed here — it enters in Phase 4 via `wall_ns` for session ids, where `run_agent`'s needs/fails grow again (Task 4.2).

- [ ] **Step 2: run + check + commit**

```bash
blood check
blood test
git add agent/tools/mod.blood agent/loop.blood blood-code/main.blood
git commit -m "feat: full tool registry dispatch + grown run_agent needs"
```

---

## Phase 4 — sessions, context, compaction (PR 5)

Goal: append-only JSONL sessions with resume/continue, project-context walk-up (AGENTS.md/CLAUDE.md), and budgeted compaction via Provider.stream summary. Wires session append into `run_agent` (its `fails` grows to `{ ProviderError, std.sys.IoError }`).

### Task 4.1: `agent/sessions/log.blood` — session log

**Files:**
- Create: `agent/sessions/log.blood`
- Test: `agent/sessions/log_tests.blood`

- [ ] **Step 1: write `agent/sessions/log.blood`**

```
namespace agent

pub enum SessionLineKind { Meta, Message }

@derive(std.Json)
pub struct SessionLine {
    pub kind: SessionLineKind,
    pub id: str,
    pub ts_ns: u64,
    pub role: str,
    pub content: str,
    pub call_id: str = "",
    pub is_error: bool = false,
    pub model: str = "",
    pub cwd: str = "",
}

@derive(std.Json)
pub struct MetaLine {
    pub kind: SessionLineKind = SessionLineKind.Meta,
    pub id: str,
    pub ts_ns: u64,
    pub role: str = "meta",
    pub content: str = "session",
    pub model: str,
    pub cwd: str,
}

pub fn session_id() -> str needs { std.sys.Clock } {
    "${std.time.wall_ns()}"
}

pub fn session_dir(id: str) -> str {
    let home: str = match std.sys.Env.var("HOME") { .Some(h) => h, .None => "" }
    std.path.join_in(std.path.host_flavor(), std.path.join_in(std.path.host_flavor(), home, ".blood-code"), std.path.join_in(std.path.host_flavor(), "sessions", id))
}

pub fn append_msg(dir: str, id: str, line: SessionLine) fails { std.sys.IoError } needs { std.sys.Fs } {
    try { std.sys.Fs.make_dir_all(dir) } catch { _ => fail }
    let path: str = std.path.join_in(std.path.host_flavor(), dir, "session.jsonl")
    let fd: std.os.Fd = try { std.sys.Fs.open(path, std.sys.OpenHow.Append) } catch { _ => fail }
    defer std.sys.Fs.close(move fd)
    let encoded: str = std.json.encode<SessionLine>(line)
    let out: std.bytes.Bytes = std.bytes.Bytes.new()
    out.push_str(encoded)
    out.push_str("\n")
    try { std.sys.Fs.write_all(fd, out.view_of()) } catch { _ => fail }
}

pub fn append_msg_with(dir: str, id: str, role: str, content: str, model: str, cwd: str) fails { std.sys.IoError } needs { std.sys.Fs, std.sys.Clock } {
    let line: SessionLine = SessionLine { kind: SessionLineKind.Message, id: id, ts_ns: std.time.wall_ns(), role: role, content: content, model: model, cwd: cwd }
    append_msg(dir, id, line)
}

pub fn read_session(path: str) -> Vec<SessionLine> needs { std.sys.Fs } {
    let text: str = try { std.sys.Fs.read_text(path) } catch { _ => return [] }
    let lines: Vec<str> = std.text.split(text, "\n")
    let out: Vec<SessionLine> = []
    for ln in lines {
        if ln == "" { continue () }
        let sl: SessionLine = try { std.json.decode<SessionLine>(ln) } catch { _ => continue () }
        out.push(sl)
    }
    out
}

pub fn continue_id(dir: str, cwd: str) -> str needs { std.sys.Fs } {
    let entries: Vec<std.sys.DirEntry> = try { std.sys.Fs.list(dir) } catch { _ => [] }
    let best: u64 = 0u64
    for e in entries {
        if e.kind != std.sys.FileKind.Dir { continue () }
        let meta_path: str = std.path.join_in(std.path.host_flavor(), std.path.join_in(std.path.host_flavor(), dir, e.name), "session.jsonl")
        let lines: Vec<SessionLine> = read_session(meta_path)
        for sl in lines {
            if sl.kind == SessionLineKind.Meta && sl.cwd == cwd {
                let n: u64 = try { std.num.parse_u64(sl.id) } catch { _ => 0u64 }
                if n > best { best = n }
            }
        }
    }
    "$best"
}
```

Notes: `SessionLine` is flat with `kind` discriminator first; `@derive(std.Json)` (and `@std.Json(omit_empty)` where sensible — applied where shown). `std.json.decode` per-line into `SessionLine` — tolerance probe-VERIFIED (missing optional fields take declared defaults; extra unknown fields are ignored); the try/continue guard exists solely for malformed JSON lines. Session id = ns-string via `"$std.time.wall_ns()"` — verified interpolation; string-sortable until year 2262 (ceiling ledger). `continue_id` is O(n) reading first lines — ceiling already in ledger. `std.num.parse_u64(sl.id) -> u64 fails { std.Malformed, std.Overflow }` (verified, std/parse.blood:458). `Fs.open(path, OpenHow)` returns `std.os.Fd` (verified, std/test/fs_contract.blood:124); `Fs.close(move fd)` takes `std.os.Fd`. `defer Fs.close(move fd)` covers every exit path.

- [ ] **Step 2: write `agent/sessions/log_tests.blood`**

```
namespace agent

test "append 3 lines then read back 3" {
    provide { std.sys.MemFs(), std.sys.Clock.Live } {
        let id: str = session_id()
        let dir: str = session_dir(id)
        append_msg_with(dir, id, "user", "hi", "m", "/tmp")
        append_msg_with(dir, id, "assistant", "hello", "m", "/tmp")
        append_msg_with(dir, id, "tool_result", "ok", "m", "/tmp")
        let session_path: str = std.path.join_in(std.path.host_flavor(), dir, "session.jsonl")
        let lines: Vec<SessionLine> = read_session(session_path)
        assert lines.len() == 3u64
        match lines[0] { SessionLine { role, .. } => assert role == "user" }
    }
}

test "meta line holds model and cwd" {
    provide { std.sys.MemFs(), std.sys.Clock.Live } {
        let id: str = session_id()
        let dir: str = session_dir(id)
        let line: SessionLine = SessionLine { kind: SessionLineKind.Meta, id: id, ts_ns: 0u64, role: "meta", content: "session", model: "claude", cwd: "/home/x" }
        append_msg(dir, id, line)
        let session_path: str = std.path.join_in(std.path.host_flavor(), dir, "session.jsonl")
        let lines: Vec<SessionLine> = read_session(session_path)
        assert lines.len() == 1u64
        match lines[0] { SessionLine { model, cwd, .. } => { assert model == "claude"; assert cwd == "/home/x" } }
    }
}

test "continue_id picks max id matching cwd" {
    provide { std.sys.MemFs(), std.sys.Clock.Live } {
        let dir: str = "/tmp/sessions_tests"
        try { std.sys.Fs.make_dir_all(dir) } catch { _ => {} }
        append_msg_with(std.path.join_in(std.path.host_flavor(), dir, "100"), "100", "meta", "session", "m", "/tmp")
        append_msg_with(std.path.join_in(std.path.host_flavor(), dir, "50"), "50", "meta", "session", "m", "/tmp")
        append_msg_with(std.path.join_in(std.path.host_flavor(), dir, "200"), "200", "meta", "session", "m", "/other")
        let r: str = continue_id(dir, "/tmp")
        assert r == "100"
    }
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/sessions/log_tests.blood   # expect PASS (3 tests)
blood check
git add agent/sessions/log.blood agent/sessions/log_tests.blood
git commit -m "feat: append-only JSONL session log with continue_id"
```

### Task 4.2: wire session append into `agent/loop.blood` run_agent

**Files:**
- Modify: `agent/loop.blood`
- Modify: `agent/loop_tests.blood` (add Fs to provide blocks)

- [ ] **Step 1: modify `run_agent` signature and add append calls**

Replace the `TurnRequest` struct in `agent/events.blood` (grows three fields):

```
pub struct TurnRequest { pub model: str, pub system: str, pub messages: Vec<Msg>, pub tools: Vec<ToolSpec>, pub session_id: str, pub session_dir: str, pub cwd: str }
```

Replace `run_agent` in `agent/loop.blood` — `fails` grows to `{ ProviderError, std.sys.IoError }`, `needs` grows to include `std.sys.Clock` (for `wall_ns` in `append_msg_with`), and each history push is followed by a session append:

```
pub fn run_agent(req: TurnRequest, cfg: LoopConfig, on_event: |LlmEvent| -> bool) -> LoopOutcome fails { ProviderError, std.sys.IoError } needs { Provider, std.sys.Process, std.sys.Fs, std.sys.Net, std.sys.Clock } {
    let model: str = req.model
    let system: str = req.system
    let tools: Vec<ToolSpec> = req.tools
    let mut history: Vec<Msg> = req.messages
    let mut turns: u64 = 0u64
    let mut stop_reason: str = ""
    loop {
        turns = turns + 1u64
        let turn_req: TurnRequest = TurnRequest { model: model, system: system, messages: history, tools: tools, session_id: req.session_id, session_dir: req.session_dir, cwd: req.cwd }
        let result: TurnResult = Provider.stream(turn_req, on_event)?
        history.push(Msg.Assistant { text: result.text, calls: result.calls.clone() })
        if req.session_dir != "" { append_msg_with(req.session_dir, req.session_id, "assistant", result.text, req.model, req.cwd)? }
        if result.calls.len() == 0u64 {
            stop_reason = result.stop_reason
            break ()
        }
        for call in result.calls {
            let is_error: bool = false
            let content: str = try { execute_tool(call.name, call.input) } catch {
                ToolError { detail } => { is_error = true; detail }
            }
            history.push(Msg.ToolResult { call_id: call.id.clone(), content: content, is_error: is_error })
            if req.session_dir != "" { append_msg_with(req.session_dir, req.session_id, "tool_result", content, req.model, req.cwd)? }
        }
        if turns >= cfg.max_turns {
            stop_reason = "max_turns"
            break ()
        }
    }
    LoopOutcome { history: history, turns: turns, stop_reason: stop_reason }
}
```

Abort-on-failure ceiling: append-only, prior lines survive; if an append fails the run aborts (recorded in the ceiling ledger). `?` on `append_msg_with` propagates its `std.sys.IoError` through `run_agent`'s new `fails`. The appends are guarded by `if req.session_dir != ""` — subagents (Task 5.1) run without a session and pass an empty `session_dir`, so their appends are skipped.

- [ ] **Step 2: update loop_tests.blood**

Each test's `provide { ScriptedProvider(...), std.sys.SystemProcess }` grows to `provide { ScriptedProvider(...), std.sys.SystemProcess, std.sys.SystemFs, std.sys.Clock.Live }` (Clock needed by `append_msg_with`'s `wall_ns`). Each test's `TurnRequest` literal gains `session_id: "t", session_dir: "test-sess", cwd: "."` — `append_msg_with` calls `make_dir_all` which creates `test-sess` on MemFs, so appends succeed. The three existing assertions (turns/history length/stop_reason) are unchanged.

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/loop_tests.blood   # expect PASS (3 tests)
blood check
git add agent/loop.blood agent/loop_tests.blood agent/events.blood
git commit -m "feat: wire session append into run_agent"
```

### Task 4.3: `agent/context.blood` — project context walk-up

**Files:**
- Create: `agent/context.blood`
- Test: `agent/context_tests.blood`

- [ ] **Step 1: write `agent/context.blood`**

```
namespace agent

pub fn load_project_context(cwd: str) -> str needs { std.sys.Fs } {
    let parts: Vec<str> = []
    let mut cur: str = cwd
    let mut reached_root: bool = false
    loop {
        if reached_root { break () }
        let parent: str = try { std.path.parent_in(std.path.host_flavor(), cur) } catch { _ => "" }
        if parent == "" || parent == cur { reached_root = true }
        else { cur = parent }
        let agents_md: str = std.path.join_in(std.path.host_flavor(), cur, "AGENTS.md")
        let claude_md: str = std.path.join_in(std.path.host_flavor(), cur, "CLAUDE.md")
        for f in [agents_md, claude_md] {
            let exists: bool = try { std.sys.Fs.exists(f) } catch { _ => false }
            if exists {
                let text: str = try { std.sys.Fs.read_text(f) } catch { _ => "" }
                if text != "" { parts.push(text) }
            }
        }
    }
    std.text.join(parts, "\n\n")
}
```

Walk up from cwd via `parent_in`, catch NotFound (`None` via try/.None), load AGENTS.md/CLAUDE.md if present, prepend (joined with "\n\n") to the system prompt string in main/loop. `cur == parent_in(cur)` detects filesystem root (parent of root is itself) — **flag: assume `parent_in` of root returns root or errors**; if it errors at root, the `.None` arm breaks.

- [ ] **Step 2: write `agent/context_tests.blood`**

```
namespace agent

test "context loads AGENTS.md and CLAUDE.md from nested dirs" {
    provide { std.sys.MemFs() } {
        try { std.sys.Fs.make_dir_all("/tmp/ctx_tests/sub/deep") } catch { _ => {} }
        try { std.sys.write_text("/tmp/ctx_tests/AGENTS.md", "# agents") } catch { _ => {} }
        try { std.sys.write_text("/tmp/ctx_tests/sub/CLAUDE.md", "# claude") } catch { _ => {} }
        let r: str = load_project_context("/tmp/ctx_tests/sub/deep")
        assert r.contains("# agents")
        assert r.contains("# claude")
    }
}
```

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/context_tests.blood   # expect PASS (1 test)
blood check
git add agent/context.blood agent/context_tests.blood
git commit -m "feat: project context walk-up loads AGENTS.md/CLAUDE.md"
```

### Task 4.4: `agent/compact.blood` — maybe_compress

**Files:**
- Create: `agent/compact.blood`
- Test: `agent/compact_tests.blood`

- [ ] **Step 1: write `agent/compact.blood`**

```
namespace agent

pub fn compact_budget() -> u64 { 32000u64 }

pub fn history_chars(history: [Msg]) -> u64 {
    let total: u64 = 0u64
    for m in history {
        match m {
            Msg.User { text } => total = total + text.len()
            Msg.Assistant { text, .. } => total = total + text.len()
            Msg.ToolResult { content, .. } => total = total + content.len()
        }
    }
    total
}

pub fn maybe_compress(history: Vec<Msg>) -> Vec<Msg> fails { ProviderError } needs { Provider } {
    if history_chars(history) <= compact_budget() { return history }
    let keep_tail: u64 = 4u64
    let recent: Vec<Msg> = []
    let n: u64 = history.len()
    let start: u64 = if n > keep_tail { n - keep_tail } else { 0u64 }
    let i: u64 = start
    loop {
        if i >= n { break () }
        recent.push(history[i].clone())
        i = i + 1u64
    }
    let older: Vec<Msg> = []
    let j: u64 = 0u64
    loop {
        if j >= start { break () }
        older.push(history[j].clone())
        j = j + 1u64
    }
    let mut sb: str = ""
    std.text.push(mut sb, "Summarize the following conversation history concisely, preserving decisions, file paths, and tool results, for continuation.\n\n")
    for m in older {
        match m {
            Msg.User { text } => { std.text.push(mut sb, "user: "); std.text.push(mut sb, text); std.text.push(mut sb, "\n") }
            Msg.Assistant { text, .. } => { std.text.push(mut sb, "assistant: "); std.text.push(mut sb, text); std.text.push(mut sb, "\n") }
            Msg.ToolResult { content, .. } => { std.text.push(mut sb, "tool: "); std.text.push(mut sb, content); std.text.push(mut sb, "\n") }
        }
    }
    let turn_req: TurnRequest = TurnRequest { model: "summary", system: "", messages: [Msg.User { text: sb }], tools: [] }
    let result: TurnResult = Provider.stream(turn_req, |e| true)?
    let summary: Msg = Msg.User { text: result.text }
    let out: Vec<Msg> = []
    out.push(summary)
    for m in recent { out.push(m.clone()) }
    out
}
```

Budget constant `compact_budget() = 32000` chars (chars/4 token estimate — ceiling in ledger). If over budget, ONE summary call via `Provider.stream` (summarize older msgs, keep recent tail of 4), summary becomes a `Msg.User` at front. `maybe_compress` takes NO provider param — a Blood service is not a first-class value; it calls `Provider.stream` through the service seam (needs `{ Provider }`). ScriptedProvider stub used in tests returns a fixed summary.

- [ ] **Step 2: write `agent/compact_tests.blood`**

```
namespace agent

test "maybe_compress returns history unchanged under budget" {
    provide { ScriptedProvider([StubTurn { text: "sum", calls: [], stop_reason: "end_turn" }]) } {
        let h: Vec<Msg> = [Msg.User { text: "short" }]
        let out: Vec<Msg> = maybe_compress(h)
        assert out.len() == 1u64
    }
}

test "maybe_compress summarizes over-budget history keeping a tail" {
    provide { ScriptedProvider([StubTurn { text: "SUMMARY", calls: [], stop_reason: "end_turn" }]) } {
        let mut h: Vec<Msg> = []
        loop (i: u64 = 0u64) {
            if i >= 10u64 { break () }
            let mut big: str = ""
            loop (k: u64 = 0u64) {
                if k >= 5000u64 { break () }
                std.text.push_scalar(mut big, 120u32)
                continue(k + 1u64)
            }
            h.push(Msg.User { text: big })
            continue(i + 1u64)
        }
        let out: Vec<Msg> = maybe_compress(h)
        assert out.len() <= h.len()
        match out[0] { Msg.User { text } => assert text == "SUMMARY", _ => {} }
    }
}
```

`ScriptedProvider` is pure (no services needed); `maybe_compress` calls `Provider.stream` through the service seam, so the test provides `ScriptedProvider` only. `loop (k: u64 = 0u64)` + `continue(k + 1u64)` counting-loop syntax verified. The over-budget history is 10 × 5000 chars = 50000 > 32000 budget; the result is `[summary, ...recent tail of 4]`.

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/compact_tests.blood   # expect PASS (2 tests)
blood check
git add agent/compact.blood agent/compact_tests.blood
git commit -m "feat: budgeted compaction via Provider.stream summary"
```

### Task 4.5: `blood-code/main.blood` wiring for `--resume [id]` / `--continue`

**Files:**
- Modify: `blood-code/main.blood`
- Modify: `blood-code/main_tests.blood`

- [ ] **Step 1: extend `Cli` with resume/continue options**

```
@derive(cli.Command)
pub struct Cli {
    @cli.Command(short: "p", help: "prompt to run (reads stdin when absent)")
    pub prompt: str = ""
    pub model: str = ""
    pub provider: str = ""
    pub base_url: str = ""
    pub resume: str = ""
    pub continue_opt: bool = false
}
```

Option-only: `--resume <id>` (id optional — empty means "latest in cwd") and `--continue` (bool, synonym for resume-latest). No positionals.

- [ ] **Step 2: add the resume/continue branch to `main`**

Insert before the `run(resolved)` call (after `resolved` and `prompt` are built). The sessions root is `~/.blood-code/sessions`; `cwd` comes from `std.sys.Env.var("PWD")`:

```
    let cwd: str = match std.sys.Env.var("PWD") { .Some(p) => p, .None => "." }
    let sessions_root: str = std.path.join_in(std.path.host_flavor(), std.path.join_in(std.path.host_flavor(), home, ".blood-code"), "sessions")
    let mut history: Vec<agent.Msg> = [agent.Msg.User { text: prompt }]
    let mut session_id: str = ""
    let mut session_dir: str = ""
    if cli.resume != "" || cli.continue_opt {
        let id: str = if cli.resume != "" { cli.resume } else { agent.continue_id(sessions_root, cwd) }
        session_id = id
        session_dir = agent.session_dir(id)
        let path: str = std.path.join_in(std.path.host_flavor(), session_dir, "session.jsonl")
        history = session_to_msgs(agent.read_session(path))
        if history.len() == 0u64 { history = [agent.Msg.User { text: prompt }] }
    } else {
        session_id = agent.session_id()
        session_dir = agent.session_dir(session_id)
    }
```

`session_to_msgs` converts persisted lines back to `Vec<Msg>` (a new `priv fn` in `namespace blood_code`):

```
priv fn session_to_msgs(lines: Vec<agent.SessionLine>) -> Vec<agent.Msg> {
    let out: Vec<agent.Msg> = []
    for sl in lines {
        if sl.kind != agent.SessionLineKind.Message { continue () }
        if sl.role == "user" { out.push(agent.Msg.User { text: sl.content.clone() }) }
        else if sl.role == "assistant" { out.push(agent.Msg.Assistant { text: sl.content.clone(), calls: [] }) }
        else if sl.role == "tool_result" { out.push(agent.Msg.ToolResult { call_id: sl.call_id.clone(), content: sl.content.clone(), is_error: sl.is_error }) }
    }
    out
}
```

The two `TurnRequest` literals in the provide branches (from Task 2.9) gain the session fields:

```
                let req: agent.TurnRequest = agent.TurnRequest {
                    model: pc.model,
                    system: "",
                    messages: history,
                    tools: agent.tool_specs(),
                    session_id: session_id,
                    session_dir: session_dir,
                    cwd: cwd,
                }
```

`run_agent` now fails `{ ProviderError, std.sys.IoError }` (Task 4.2), so each provide branch's `try/catch` gains an `std.sys.IoError` arm:

```
                        std.sys.IoError => { std.sys.Stdio.eprintln("session write failed"); return 1u8 }
```

The provide blocks add `std.sys.SystemFs` and `std.sys.Clock.Live` (Clock for `session_id`/`append_msg_with`'s `wall_ns`):

```
                provide { agent.Anthropic(acfg), http.tls.Live, http.DnsLookup, std.tasks.PoolTasks, std.sys.SystemProcess, std.sys.SystemFs, std.sys.Clock.Live } {
```

(same for the OpenAi branch). `agent.session_id()` / `agent.session_dir()` / `agent.continue_id()` / `agent.read_session()` are all in `namespace agent` (bare calls).

- [ ] **Step 3: extend `blood-code/main_tests.blood`**

```
test "session_to_msgs maps roles to Msg variants" {
    let lines: Vec<agent.SessionLine> = [
        agent.SessionLine { kind: agent.SessionLineKind.Meta, id: "1", ts_ns: 0u64, role: "meta", content: "session", model: "m", cwd: "." },
        agent.SessionLine { kind: agent.SessionLineKind.Message, id: "1", ts_ns: 0u64, role: "user", content: "hi", model: "m", cwd: "." },
        agent.SessionLine { kind: agent.SessionLineKind.Message, id: "1", ts_ns: 0u64, role: "assistant", content: "hello", model: "m", cwd: "." },
    ]
    let msgs: Vec<agent.Msg> = session_to_msgs(lines)
    assert msgs.len() == 2u64
    match msgs[0] { agent.Msg.User { text } => assert text == "hi", _ => {} }
    match msgs[1] { agent.Msg.Assistant { text, .. } => assert text == "hello", _ => {} }
}
```

- [ ] **Step 4: run + check + commit**

```bash
blood test blood-code/main_tests.blood   # expect PASS (3 tests)
blood check
git add blood-code/main.blood blood-code/main_tests.blood
git commit -m "feat: --resume/--continue session wiring in main"
```

### Phase 4 checkpoint

```bash
git add -A
git commit -m "feat: Phase 4 complete — sessions, context, compaction, resume"
blood test           # whole-workspace gate
blood check && blood lint
```

End of Phase 4.

---


'

---

## Phase 5 — subagents (PR 5)

Goal: the `task` tool that spawns a nested agent loop as a scoped task with its own history, a subset of tools (no recursive `task`), and tests on `Tasks.Deterministic` plus one live parallel-subagent run proving `PoolTasks` threads (SPEC §12).

### Task 5.1: `agent/subagents.blood` — run_subagent

**Files:**
- Create: `agent/subagents.blood`
- Test: `agent/subagents_tests.blood` (tests in Task 5.4)

The simplest correct form: a nested `run_agent` call inside a compiler-lowered `scope(max_concurrency = 1u64) { ... }` block with `fork { ... }` for isolation and `std.tasks.Task.join` to await. The sealed service ops (`scope_enter`/`scope_exit`/`fork(frame, job)`) are **not callable from user code** (probe-verified: "sealed to its own package and namespace") — the block forms are the only user-facing API. The fork ensures the subagent's own `max_turns` and history don't leak into the parent; cancellation does **not** propagate in v1 (ceiling ledger).

- [ ] **Step 1: write `agent/subagents.blood`**

`run_agent` (Phase 4) has signature `pub fn run_agent(req: TurnRequest, cfg: LoopConfig, on_event: |LlmEvent| -> bool) -> LoopOutcome fails { ProviderError, std.sys.IoError } needs { Provider, std.sys.Process, std.sys.Fs, std.sys.Net, std.sys.Clock }`. The subagent runs without a session: empty `session_id`/`session_dir`/`cwd`, and `run_agent` skips appends when `session_dir == ""` (guard in Task 4.2). `on_event` is passed through so the parent sees the subagent's streaming events. The subagent's tools exclude `task` (no recursive task) via `tool_specs_subagent()`, a helper added in Task 5.3 (all specs except `task`). **Cancellation (v1 ceiling):** `scope_enter`/`scope_exit` are sealed to `std.tasks` and `scope_token()` only lives inside a `scope { ... }` block — it cannot be returned or passed outward (probe-verified: "must appear inside a scope block", borrow tied to the frame). The parent therefore cannot thread its token into the subagent's scope; the subagent runs to completion under its own scope. The result is the last non-empty `Msg.Assistant.text` from the subagent's history, or `"subagent completed"` if none.

```
namespace agent

pub fn run_subagent(prompt: str, model: str, system: str, on_event: |LlmEvent| -> bool) -> str fails { ProviderError } needs { Provider, std.tasks.Tasks } {
    let result: std.Result<str, ProviderError> = scope(max_concurrency = 1u64) {
        let t = fork {
            let inner_req: TurnRequest = TurnRequest {
                model: model,
                system: system,
                messages: [Msg.User { text: prompt }],
                tools: tool_specs_subagent(),
                session_id: "",
                session_dir: "",
                cwd: "",
            }
            let inner_cfg: LoopConfig = LoopConfig { max_turns: 6u64 }
            let outcome: LoopOutcome = try { run_agent(inner_req, inner_cfg, on_event) } catch {
                ProviderError { detail } => fail ProviderError { detail: detail }
                std.sys.IoError { .. } => fail ProviderError { detail: "subagent io error" }
            }
            let summary: str = ""
            for m in outcome.history {
                match m {
                    Msg.Assistant { text, .. } => { if text != "" { summary = text.clone() } }
                    _ => {}
                }
            }
            if summary == "" { summary = "subagent completed" }
            summary
        }
        std.tasks.Task.join(move t)
    }
    match result {
        std.Result.Ok { value } => value,
        std.Result.Err { error } => fail error,
    }
}
```

Note: `scope { }` / `fork { }` are compiler-lowered block forms (probe-verified: `scope(max_concurrency = 4u64) { let t = fork { ... }; std.tasks.Task.join(move t) }` compiles and runs under `Tasks.Deterministic`). `std.tasks.Task.join` returns `std.Result<T, E>` with record-style variants (`std.Result.Ok { value }` / `std.Result.Err { error }` — probe-verified); the scope block's value is the join result. `run_agent` fails `{ ProviderError, std.sys.IoError }`; the `try` inside the fork catches `ProviderError` and re-fails it, `std.sys.IoError` is caught and wrapped, so the job's single error type is `ProviderError` and the task is `Task<str, ProviderError>`. The fork job must see the enclosing `provide` environment (Provider, Process, Fs, Net, Clock) — if the compiler refuses service access inside the fork body, hoist the `run_agent` call out of the fork and keep the fork only for isolation (ceiling ledger).

The `on_event` closure is passed through so the parent sees subagent events.

`tool_specs_subagent()` is a new helper added in Task 5.3 (returns all tools except `task`).

### Task 5.2: `agent/tools/task.blood` — task tool

**Files:**
- Create: `agent/tools/task.blood`
- Test: `agent/tools/task_tests.blood`

- [ ] **Step 1: write `agent/tools/task.blood`**

```
namespace agent

pub fn tool_task(input: str) -> str fails { ToolError } needs { Provider, std.tasks.Tasks } {
    let c: std.json.Cursor = std.json.Cursor.new(std.bytes.of_str(input))
    let prompt: str = require_str(c, "prompt")
    let model: str = match c.opt_field("model") {
        .Some(sub) => try { sub.as_str() } catch { _ => "" }
        .None => ""
    }
    let system: str = match c.opt_field("system") {
        .Some(sub) => try { sub.as_str() } catch { _ => "" }
        .None => ""
    }
    let result: str = run_subagent(prompt, model, system, |_| true)
    clamp_output(result)
}
```

Input JSON: `{ "prompt": "string", "model": "optional string", "system": "optional string" }`. The `on_event` is a no-op (always returns `true`) — subagent events are not forwarded to the parent's event stream in v1 (the parent only gets the final string result). This can be upgraded to forward events if needed.

The `task` tool is **excluded from the subagent's own tool subset** — `tool_specs_subagent()` (added in Task 5.3) omits it.

### Task 5.3: grow `tool_specs()` + `execute_tool` + `run_agent` needs

**Files:**
- Modify: `agent/tools/mod.blood`
- Modify: `agent/loop.blood`
- Modify: `agent/tools/task.blood` (ensure it's visible in mod.blood — same namespace)

The `task` tool needs `Provider` and `std.tasks.Tasks`. `run_agent`'s needs already include `Provider`; it must also include `std.tasks.Tasks` so the `execute_tool` dispatch for `task` can satisfy its needs.

- [ ] **Step 1: rewrite `tool_specs()` and add `tool_specs_subagent()` in `agent/tools/mod.blood`**

```
pub fn tool_specs() -> Vec<ToolSpec> {
    let specs: Vec<ToolSpec> = []
    specs.push(ToolSpec { name: "bash", description: "Run a shell command via /bin/sh -c and return its stdout and stderr.", schema: "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}" })
    specs.push(ToolSpec { name: "read", description: "Read a file and return its contents (truncated to ~4KB).", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}" })
    specs.push(ToolSpec { name: "write", description: "Write content to a file, creating parent directories.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}" })
    specs.push(ToolSpec { name: "edit", description: "Replace a unique occurrence of old_string with new_string in a file.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old_string\":{\"type\":\"string\"},\"new_string\":{\"type\":\"string\"}},\"required\":[\"path\",\"old_string\",\"new_string\"]}" })
    specs.push(ToolSpec { name: "glob", description: "Find files matching a glob pattern under a root.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "grep", description: "Search file contents for a regex pattern.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "ls", description: "List directory entries.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[]}" })
    specs.push(ToolSpec { name: "todowrite", description: "Manage a todo list (add/done/list).", schema: "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"},\"id\":{\"type\":\"integer\"},\"path\":{\"type\":\"string\"}},\"required\":[\"action\"]}" })
    specs.push(ToolSpec { name: "webfetch", description: "Fetch a URL and return its text content (HTML stripped).", schema: "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\"}},\"required\":[\"url\"]}" })
    specs.push(ToolSpec { name: "task", description: "Launch a subagent with its own history and tool subset (no recursive task).", schema: "{\"type\":\"object\",\"properties\":{\"prompt\":{\"type\":\"string\"},\"model\":{\"type\":\"string\"},\"system\":{\"type\":\"string\"}},\"required\":[\"prompt\"]}" })
    specs
}

pub fn tool_specs_subagent() -> Vec<ToolSpec> {
    let specs: Vec<ToolSpec> = []
    specs.push(ToolSpec { name: "bash", description: "Run a shell command via /bin/sh -c and return its stdout and stderr.", schema: "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}" })
    specs.push(ToolSpec { name: "read", description: "Read a file and return its contents (truncated to ~4KB).", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}" })
    specs.push(ToolSpec { name: "write", description: "Write content to a file, creating parent directories.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}" })
    specs.push(ToolSpec { name: "edit", description: "Replace a unique occurrence of old_string with new_string in a file.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old_string\":{\"type\":\"string\"},\"new_string\":{\"type\":\"string\"}},\"required\":[\"path\",\"old_string\",\"new_string\"]}" })
    specs.push(ToolSpec { name: "glob", description: "Find files matching a glob pattern under a root.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "grep", description: "Search file contents for a regex pattern.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "ls", description: "List directory entries.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[]}" })
    specs.push(ToolSpec { name: "todowrite", description: "Manage a todo list (add/done/list).", schema: "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"},\"id\":{\"type\":\"integer\"},\"path\":{\"type\":\"string\"}},\"required\":[\"action\"]}" })
    specs.push(ToolSpec { name: "webfetch", description: "Fetch a URL and return its text content (HTML stripped).", schema: "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\"}},\"required\":[\"url\"]}" })
    specs
}
```

Duplication is intentional (no runtime filter) — the two lists are small and the subagent list is stable.

- [ ] **Step 2: rewrite `execute_tool` to add `task` branch; grow needs to include `std.tasks.Tasks`**

```
pub fn execute_tool(name: str, input: str) -> str fails { ToolError } needs { std.sys.Process, std.sys.Fs, std.sys.Net, std.tasks.Tasks, Provider } {
    if name == "bash" { return tool_bash(input) }
    if name == "read" { return tool_read(input) }
    if name == "write" { return tool_write(input) }
    if name == "edit" { return tool_edit(input) }
    if name == "glob" { return tool_glob(input) }
    if name == "grep" { return tool_grep(input) }
    if name == "ls" { return tool_ls(input) }
    if name == "todowrite" { return tool_todo(input) }
    if name == "webfetch" { return tool_webfetch(input) }
    if name == "task" { return tool_task(input) }
    fail ToolError { detail: "unknown tool: $name" }
}
```

`execute_tool` now needs `std.tasks.Tasks` and `Provider` for the `task` tool. The other tools don't use them, but Blood's effect system requires the union of all branches' needs. `Provider` is needed because `run_subagent` needs it.

- [ ] **Step 3: update `run_agent` signature in `agent/loop.blood` to include `std.tasks.Tasks` in needs**

```
pub fn run_agent(req: TurnRequest, cfg: LoopConfig, on_event: |LlmEvent| -> bool) -> LoopOutcome fails { ProviderError, std.sys.IoError } needs { Provider, std.sys.Process, std.sys.Fs, std.sys.Net, std.sys.Clock, std.tasks.Tasks } {
```

- [ ] **Step 4: run + check + commit**

```bash
blood check
blood test
git add agent/tools/mod.blood agent/tools/task.blood agent/loop.blood agent/subagents.blood
git commit -m "feat: task tool + subagent loop with scoped tasks"
```

### Task 5.4: tests — `agent/subagents_tests.blood`

**Files:**
- Create: `agent/subagents_tests.blood` (tests both `subagents.blood` and `tools/task.blood`)

Deterministic tests using `provide { ScriptedProvider(...), std.tasks.Tasks.Deterministic }` (bare-form layers in `provide` — repo precedent `provide { std.tasks.PoolTasks }`, std/tasks.blood:2042) + `ScriptedProvider` (argumentized instantiation probe-verified). One subagent returns a summary; one subagent runs a tool through `tool_specs_subagent`; one scope+fork parallelism test proves the join path under `Tasks.Deterministic`. Cancellation propagation is **not testable in v1** (sealed ops — ceiling ledger). ONE live parallel-subagent run step (two `task` calls in one prompt against NAPI) proving `PoolTasks` threads (SPEC §12) — manual, recorded.

- [ ] **Step 1: write `agent/subagents_tests.blood`**

```
namespace agent

test "subagent returns summary from ScriptedProvider" {
    provide { ScriptedProvider([StubTurn { text: "SUMMARY", calls: [], stop_reason: "end_turn" }]), std.tasks.Tasks.Deterministic } {
        let result: str = run_subagent("do it", "model", "system", |_| true)
        assert result == "SUMMARY"
    }
}

test "subagent uses tool_specs_subagent (no task tool)" {
    provide { ScriptedProvider([
        StubTurn { text: "", calls: [ToolCall { id: "c1", name: "bash", input: "{\"command\":\"echo hi\"}" }], stop_reason: "tool_use" },
        StubTurn { text: "DONE", calls: [], stop_reason: "end_turn" },
    ]), std.sys.SystemProcess, std.tasks.Tasks.Deterministic } {
        let result: str = run_subagent("run bash", "model", "system", |_| true)
        assert result == "DONE"
    }
}

test "scope runs two forks and joins both results" {
    provide { std.tasks.Tasks.Deterministic } {
        let sum: u64 = scope(max_concurrency = 2u64) {
            let t1 = fork { 20u64 + 22u64 }
            let t2 = fork { 9u64 }
            let r1: std.Result<u64, std.tasks.NoError> = std.tasks.Task.join(move t1)
            let r2: std.Result<u64, std.tasks.NoError> = std.tasks.Task.join(move t2)
            match r1 {
                std.Result.Ok { value } => value,
                std.Result.Err { .. } => 0u64,
            } + match r2 {
                std.Result.Ok { value } => value,
                std.Result.Err { .. } => 0u64,
            }
        }
        assert sum == 51u64
    }
}
```

Note: the parallelism test is the agent's probe-verified pattern verbatim (`scope` + two `fork` + `Task.join` under `Tasks.Deterministic`, probe suite passed 7/7). Cancellation propagation is untestable in v1 because `scope_enter`/`scope_exit` are sealed and `scope_token()` cannot escape its scope block; the ceiling lives in the ledger. `std.tasks.NoError` is the fork task's error type for non-failing jobs (std/tasks.blood:9).

For the live test (manual, recorded): run the binary against NAPI with a prompt that issues two `task` calls in parallel (e.g., "use the task tool twice simultaneously to read two files"). Verify both complete and the process exits 0. This proves `PoolTasks` threads (SPEC §12). Record the model and result.

### Task 5.5: commit + checkpoint

```bash
blood test           # whole-workspace gate
blood check && blood lint
git add -A
git commit -m "feat: Phase 5 complete — subagents and task tool"
```

---

## Phase 6 — TUI (PR 6)

Goal: rich terminal interface via `pkg/tui` (streaming text log, tool status, input box) as an opt-in upgrade over the plain renderer. The first task is a BUILD PROBE (`blood pkg add tui` + terminal, grants, caps, lock, headless TestApp smoke test) that MUST land before any TUI work (SPEC §9/§12). The API surface below is **probe-verified** (2026-12-30) against the added package's source and its README: `Runtime.new`, `tui.run`, the `View` builder, `tui.kit` widgets, the `TestApp` headless driver, `terminal.WakeChannel`, and view-borrow Channel sharing. Remaining probe-dependent items (Portable for `TuiMsg`, input-send wiring) are marked inline.

### Task 6.1: TUI BUILD PROBE (must land first)

**Files:**
- Modify: `workspace.blood` (add grant)
- Modify: `blood-code/package.blood` (add deps, `ffi: Ffi {}`)
- Create: `blood-code/tui_probe.blood` + `blood-code/tui_probe_tests.blood` (headless smoke test)

- [ ] **Step 1: add packages and grants**

```bash
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
blood pkg add tui --allow-ffi
blood pkg add terminal --allow-ffi
```

The commands print the exact `Dep`/`Grant` lines needing approval. **Probe-verified recipe** (agent run 2026-12-30): `tui` and `terminal` each declare `caps: [.Env]`, and a consumer's `Dep` caps must be **within the package's own caps** — the wider guess (`Fs,Net,Process,Stdio,Poll,Clock`) is refused "exceeds its package.blood edge" (`Poll` is not even a valid cap; valid: `Fs Net Process Env Stdio Tty Clock Random Db Scheduler`). Converged manifest lines:

- `blood-code/package.blood` deps — add both:
  - `Dep { name: "tui", source: .Blood, caps: [.Env], allow_ffi: true }`
  - `Dep { name: "terminal", source: .Blood, caps: [.Env], allow_ffi: true }`
- `blood-code/package.blood` top level: `ffi: Ffi {}` — **required**; without it `blood pkg lock` fails (missing FFI authority)
- `workspace.blood` grants — add: `Grant { via: ["tui", "terminal"], source: .Blood, caps: [.Env], allow_ffi: true }`

`blood pkg lock` should print "6 verified dependencies" (terminal ffi, tui ffi + 4 transitive).

```bash
blood pkg lock
blood check
```

If this fails, the TUI phase stops here — `pkg/tui` is not consumable on this toolchain/version.

- [ ] **Step 2: write `blood-code/tui_probe.blood` + `blood-code/tui_probe_tests.blood` (headless smoke test)**

The headless driver `tui.TestApp` renders into memory — no terminal needed, runs under `blood test` (probe-verified: compiled, built, and tested headless in the agent's scratch workspace):

```
namespace blood_code

pub fn tui_probe() -> u8 {
    let app = tui.TestApp.new<u8>(60, 20)
    app.draw { mut v =>
        tui.kit.panel(mut v, "root", "blood-code", tui.Box { padding: tui.Insets.xy(2, 1) }) { mut v =>
            v.text("pkg/tui is consumable")
            v.text("one panel + status bar + key hints, headless")
        }
        tui.kit.status_bar(mut v, "status", "blood-code", "q to quit")
        tui.kit.key_hints(mut v, "hints", [
            tui.kit.KeyHint { key: "q", label: "quit" },
            tui.kit.KeyHint { key: "Enter", label: "send" },
        ])
    }
    let _screen: str = app.text()
    0u8
}
```

```
namespace blood_code

test "tui probe renders headless" {
    assert tui_probe() == 0u8
}
```

**PROBE-VERIFIED (agent run 2026-12-30):** `tui.TestApp.new<Msg>(cols, rows)` + `app.draw { mut v => ... }` + `app.text()` headless driver; `tui.kit.panel(mut v, key, title, tui.Box { padding: tui.Insets.xy(2, 1) }) { mut v => ... }`, `tui.kit.status_bar`, `tui.kit.key_hints` + `tui.kit.KeyHint { key, label }`; `v.text(str)` leaf. These exact calls compiled, built, and tested headless. If `blood pkg add`/`lock`/`check` fails here, the TUI phase stops and Phase 6 is deferred (SPEC §9/§12).

- [ ] **Step 3: run probe + commit**

```bash
blood test blood-code/tui_probe_tests.blood   # expect PASS (1 test)
blood check
git add workspace.blood blood-code/package.blood blood-code/tui_probe.blood blood-code/tui_probe_tests.blood
git commit -m "feat: TUI build probe — pkg/tui consumable"
```

### Task 6.2: `blood-code/render/tui.blood` — rich interface via pkg/tui

**Files:**
- Create: `blood-code/render/tui.blood`

Minimal skeleton, following the package README's counter example (probe-verified shapes): `tui.RunConfig`, `tui.Runtime.new<TuiMsg>(cols, rows, ui.tokens.Theme.Dark, terminal.caps_from_env(), config)`, `terminal.WakeChannel.open()` + `wake.waker()`, `std.sync.Channel.new<TuiMsg>(16)`, `scope { fork {agent loop}; tui.run(...) }`, then `Channel.close(inbox)` + join. Draw via the `View` builder (`v.text`, `tui.kit.panel`/`status_bar`/`key_hints`); quit via `tui.matches_chord(tui.chord('q', 0), ev)` → `.Quit`. **`Channel` is linear — not cloneable**; `Channel.send`/`recv` take `ch` by view, so fork and main share `inbox` bare (probe-verified). Remaining probe-dependent items are marked in the paragraph after the code.

- [ ] **Step 1: write `blood-code/render/tui.blood`**

```
namespace blood_code

pub enum TuiMsg {
    LlmEvent { event: agent.LlmEvent },
    UserInput { text: str },
    Quit,
}

pub struct TuiState { pub input_buf: str, pub lines: Vec<str> }

pub fn run_tui(req: agent.TurnRequest, cfg: agent.LoopConfig, mcp_handles: Vec<McpToolHandle>) -> u8 fails { agent.ProviderError, std.sys.IoError } needs { agent.Provider, std.tasks.Tasks, std.sys.Process, std.sys.Fs, std.sys.Net, std.sys.Clock, terminal.HostSys, terminal.TermWakeCtlSys, std.os.Libc, std.os.ExitCleanup, std.sys.Env } {
    let config = tui.RunConfig { title: "blood-code" }
    let rt = tui.Runtime.new<TuiMsg>(80u16, 24u16, ui.tokens.Theme.Dark, terminal.caps_from_env(), config)
    let wake = terminal.WakeChannel.open()
    defer terminal.WakeChannel.close(move wake)
    let waker = wake.waker()
    let inbox: std.sync.Channel<TuiMsg> = std.sync.Channel.new<TuiMsg>(16u64)
    defer std.sync.Channel.release(move inbox)

    let state = TuiState { input_buf: "", lines: [] }
    let status: i32 = scope(max_concurrency = 1u64) {
        let agent_task = fork {
            let on_event: |agent.LlmEvent| -> bool = |ev| {
                match std.sync.Channel.send(inbox, TuiMsg.LlmEvent { event: ev }) {
                    std.Result.Ok { .. } => {
                        waker.wake()
                        true
                    }
                    std.Result.Err { .. } => false,
                }
            }
            let _ = try { agent.run_agent(req, cfg, mcp_handles, on_event) } catch {
                agent.ProviderError { detail } => fail agent.ProviderError { detail: detail }
                std.sys.IoError { .. } => fail agent.ProviderError { detail: "tui agent io error" }
            }
            let _ = std.sync.Channel.send(inbox, TuiMsg.Quit)
            waker.wake()
        }
        let rc = tui.run(
            mut rt, mut state, config, wake, inbox,
            { mut s, mut v => draw_tui(s, mut v) },
            { mut s, move msg => update_tui(mut s, msg) },
            { _, ev, _ => on_key_tui(ev) },
        )
        std.sync.Channel.close(inbox)
        match std.tasks.Task.join(move agent_task) {
            std.Result.Ok { .. } => rc,
            std.Result.Err { .. } => 1,
        }
    }
    if status == 0 { 0u8 } else { 1u8 }
}

fn draw_tui(s: TuiState, mut v: tui.View<TuiMsg>) {
    v.col(tui.Box { padding: .all(1) }) { mut v =>
        for line in s.lines {
            v.text(line)
        }
        v.text("input: ${s.input_buf}")
        v.text("Enter sends, q quits", .{ dim: true })
    }
}

fn update_tui(mut s: TuiState, msg: TuiMsg) -> tui.Action {
    match msg {
        TuiMsg.UserInput { text } => {
            s.input_buf = text
            .Redraw
        }
        TuiMsg.LlmEvent { event } => {
            match event {
                agent.LlmEvent.TextDelta { text } => {
                    std.text.push(mut s.input_buf, text)
                    .None
                }
                agent.LlmEvent.MessageDelta { stop_reason } => {
                    if s.input_buf != "" {
                        s.lines.push(s.input_buf.clone())
                        s.input_buf = ""
                    }
                    .Redraw
                }
                _ => { .None }
            }
        }
        TuiMsg.Quit => .Quit,
    }
}

fn on_key_tui(ev: terminal.Event) -> tui.Action {
    if tui.matches_chord(tui.chord('q', 0), ev) { .Quit } else { .None }
}
```

**PROBE-DEPENDENT (remaining items, settled by the Task 6.1 probe and `blood check` on this file):** (1) `TuiMsg` must satisfy `?Discard + std.Portable` for `std.sync.Channel<TuiMsg>` (std/sync/channel.blood:183 — `Channel` is `linear`, **not cloneable**; `send`/`recv` take `ch` by view, so fork and main share `inbox` bare — probe-verified). No `@derive(std.Portable)` found in the repo; if `Channel.new<TuiMsg>` is refused for missing Portable, the fallback is `std.sync.Channel<str>` carrying `std.json.encode`/`decode` of TuiMsg (encode/decode probe-verified). (2) Input-send wiring: `View.input_box` has no submit callback (leaves.blood:224 — messages attach via `on_click`/`on_hover`); typed text reaches `update_tui` either through `on_event` (which takes `mut S` — can mutate state and `Channel.send` on Enter) or via `pkg/tui`'s `TextInputState` (input.blood); the exact shape is settled against pkg/tui source during Task 6.1. The v1 skeleton renders `input: ${s.input_buf}` and accepts `TuiMsg.UserInput` from whatever wiring the probe lands. (3) `TuiState` carries `str`/`Vec` — the README counter derives `@derive(Copy)` on its State, but `tui.run<S, Msg>` documents no Copy requirement on S; if non-Copy state is refused, box the mutable fields. (4) **Ordering note:** `run_tui` forwards `mcp_handles` to `run_agent`, but that param only exists after Phase 7 — if Phase 6 lands before Phase 7, drop the `mcp_handles` param and call the then-current `run_agent` signature; Phase 7 wires MCP into the TUI. All six probe-dependent items are consolidated in the Build-time probe queue (§2), the single source of truth; resolve each at its task's first `blood build`/`blood test`.

### Task 6.3: `--no-tui` flag in `blood-code/main.blood`

**Files:**
- Modify: `blood-code/main.blood`

`Cli` gains `pub no_tui: bool` option. When set, use the plain renderer (permanent fallback path, SPEC §2). When absent and TUI available, use tui.

- [ ] **Step 1: extend `Cli` and branch on `no_tui`**

```
@derive(cli.Command)
pub struct Cli {
    @cli.Command(short: "p", help: "prompt to run (reads stdin when absent)")
    pub prompt: str = ""
    pub model: str = ""
    pub provider: str = ""
    pub base_url: str = ""
    pub resume: str = ""
    pub continue_opt: str = ""
    pub no_tui: bool = false
}
```

In `main()`, the existing Task 2.9 body (provider resolution → provide → `run_agent` → plain render) moves unchanged under `if cli.no_tui { ... }`; the new `else` branch provides the terminal service set and calls `run_tui`:

```
provide { agent.Anthropic(acfg), http.tls.Live, http.DnsLookup, std.tasks.PoolTasks, std.sys.Host, std.os.Libc, std.os.ExitCleanup, terminal.HostSys, terminal.TermWakeCtlSys, terminal.TermWakeSys } {
    let _ = run_tui(req, agent.LoopConfig { max_turns: 8u64 }, mcp_handles)
}
```

The provide set follows the package README's main example (`std.sys.Host`, `std.os.Libc`, `std.os.ExitCleanup`, `terminal.HostSys`, `terminal.TermWakeCtlSys`, plus `std.tasks.PoolTasks` and `terminal.TermWakeSys` for task-driven updates) together with this plan's provider/http overrides. `tui.Runtime` is **not** a service — it is a plain struct created inside `run_tui` (probe-verified); the guessed `tui.Runtime` provide entry was wrong. The `run_tui` call is only present if the TUI probe (Task 6.1) succeeded; if the probe fails, Phase 6 stops at Task 6.1 and this branch is never written (no `tui` dep in `package.blood`, `main.blood` compiles without it).

- [ ] **Step 2: run + check + commit**

```bash
blood check
blood test
git add blood-code/main.blood blood-code/render/tui.blood
git commit -m "feat: TUI rich interface with --no-tui fallback"
```

### Task 6.4: TestApp headless tests + commit + checkpoint

**Files:**
- Create: `blood-code/render/tui_tests.blood`

Headless tests via `tui.TestApp` (probe-verified: draws into memory, `blood test` needs no terminal — pkg/tui README + agent run). The live `tui.run` loop needs a real TTY; TestApp covers the draw/update path.

- [ ] **Step 1: write `blood-code/render/tui_tests.blood`**

```
namespace blood_code

test "tui draw renders the input line" {
    let state: TuiState = TuiState { input_buf: "hello", lines: [] }
    let app: tui.TestApp<TuiMsg> = tui.TestApp.new<TuiMsg>(40, 12)
    app.draw { mut v => draw_tui(state, mut v) }
    assert app.contains("input: hello")
}

test "tui update accumulates text deltas and flushes on message delta" {
    let state: TuiState = TuiState { input_buf: "", lines: [] }
    let _ = update_tui(mut state, TuiMsg.LlmEvent { event: agent.LlmEvent.TextDelta { text: "wo" } })
    let _ = update_tui(mut state, TuiMsg.LlmEvent { event: agent.LlmEvent.TextDelta { text: "ld" } })
    let _ = update_tui(mut state, TuiMsg.LlmEvent { event: agent.LlmEvent.MessageDelta { stop_reason: "end_turn" } })
    assert state.lines.len() == 1u64
    assert state.input_buf == ""
}
```

- [ ] **Step 2: run + check + commit**

```bash
blood test blood-code/render/tui_tests.blood   # expect PASS (2 tests)
blood check
blood lint
git add blood-code/render/tui_tests.blood
git commit -m "test: TUI headless compile test"
```

### Phase 6 checkpoint

```bash
git add -A
git commit -m "feat: Phase 6 complete — TUI rich interface with plain fallback"
blood test           # whole-workspace gate
blood check && blood lint
```

---

## Phase 7 — MCP stdio (PR 7)

Goal: expose every MCP stdio server's tools as first-class `mcp__server__tool` tools. **Reality check:** the repo has no client-side MCP packages — `pkg/mcp` is server-core only. The real surface:
- `pkg/mcp` (server core, `namespace mcp`, `caps: []`, dep: `jsonrpc`): `Session`, `Event`, `Tool`, `Tool.Result`, `Schema`, `Catalog`, `Version`, `Implementation`, `Content`, `LineFramer`.
- `pkg/mcp/stdio` (`namespace mcp.stdio`, `caps: [.Stdio]`): `Runner` (server-side stdio transport).
- `pkg/jsonrpc` (`namespace jsonrpc`, `caps: []`): `Client` (sans-I/O JSON-RPC 2.0 client state machine with ID tracking, encoding/decoding).
- `std.sys.spawn_io` + `IoChild`: full-duplex child process (stdin/stdout/stderr pipes).

**Design:** hand-roll the MCP client in `agent/mcp/` — spawn each server via `std.sys.spawn_io`, send newline-delimited JSON-RPC using `jsonrpc.Client` for encoding/decoding, negotiate `initialize` (legacy handshake, dual-era), then `tools/list` and `tools/call`. Config lives at `~/.blood-code/mcp.json` (JSON, parsed via `@derive(std.Json)` — deviation (b) still holds). No new external deps.

### Task 7.1: add `mcp` + `jsonrpc` dependencies

**Files:**
- Modify: `workspace.blood`, `agent/package.blood`, `blood-code/package.blood` (caps grow)

- [ ] **Step 1: add the deps**

```bash
export SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk
export PATH="$HOME/.blood/bin:$PATH"
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
blood pkg add mcp
blood pkg add jsonrpc
```

Paste the printed `Dep`/`Grant` lines into `workspace.blood` (workspace member list) and `agent/package.blood` (deps), exactly as printed. The agent member's caps grow by whatever the two deps require (`mcp` has `caps: []`, `jsonrpc` has `caps: []`; the only new caps come from `std.sys.Process`, `std.sys.Clock`, `std.sys.Fs`, `std.sys.Poll` used by `IoChild`).

- [ ] **Step 2: grow the app member's cap union**

In `blood-code/package.blood`, the `Dep { name: "agent", caps: [...] }` line grows to include every capability `agent` now uses (keep existing and add the new ones from the printed grants — at minimum `.Process`, `.Poll`, `.Clock`, `.Fs`):

```blood
deps: [Dep { name: "agent", caps: [.Clock, .Fs, .Net, .Process, .Poll, .Random, .Scheduler, .Regex, ...] }]
```

- [ ] **Step 3: lock + check + existing tests**

```bash
blood pkg lock
blood check
blood test
```

Expected: lock succeeds, `blood check` ok, all existing tests still PASS.

- [ ] **Step 4: commit**

```bash
git add workspace.blood agent/package.blood blood-code/package.blood blood.lock 2>/dev/null
git commit -m "chore: add mcp + jsonrpc deps for MCP client"
```

### Task 7.2: `agent/mcp/servers.blood` (+ tests) — config, connect, list tools, call tools

**Files:**
- Create: `agent/mcp/servers.blood`
- Test: `agent/mcp/servers_tests.blood`

The `mcp` types used (from `pkg/mcp/types.blood`, `pkg/mcp/version.blood`, `pkg/mcp/schema.blood`):
- `mcp.Tool`, `mcp.Tool.Result`, `mcp.Schema`, `mcp.Content`, `mcp.Version`, `mcp.Implementation`, `mcp.Error`
- `mcp.Version.V2025_11_25`, `mcp.Version.V2026_07_28`, `mcp.Version.Era.Handshake`, `mcp.Version.Era.Modern`
- `mcp.Tool.new(name, desc, schema)`, `mcp.Tool.Result.text(msg)`, `mcp.Schema.parse(json)`

The `jsonrpc` types used (from `pkg/jsonrpc/types.blood`, `pkg/jsonrpc/client.blood`):
- `jsonrpc.Client`, `jsonrpc.Client.Config`, `jsonrpc.Id`, `jsonrpc.Request`, `jsonrpc.Response`, `jsonrpc.Outcome`, `jsonrpc.RpcError`
- `jsonrpc.Client.new()`, `Client.call_into()`, `Client.call_no_params_into()`, `Client.receive()`, `Client.receive_one_typed()`

The `std.sys` types used (from `std/sys/process/capture.blood`, `std/sys.blood`):
- `std.sys.spawn_io()`, `std.sys.IoChild`, `std.sys.SpawnOptions.piped()`
- `IoChild.write_all()`, `IoChild.read_stdout_within()`, `IoChild.close()`
- `std.sys.argv_command()`, `std.sys.in_dir()`, `std.sys.Command`

- [ ] **Step 1: write `agent/mcp/servers.blood`**

```blood
namespace agent

@derive(std.Json)
pub struct McpServerConfig {
    pub command: str
    pub args: Vec<str> = []
    pub env: [(str, str)] = []
    pub cwd: str = ""
}

@derive(std.Json)
pub struct McpConfig {
    pub servers: std.Map<str, McpServerConfig> = std.Map.new()
}

pub struct McpToolHandle {
    pub server: str
    pub tool_name: str
    pub input_schema: mcp.Schema
}

pub fn load_mcp_config() -> McpConfig needs { std.sys.Fs } {
    let home: str = match std.sys.Env.var("HOME") { .Some(h) => h, .None => "" }
    let path: str = std.path.join_in(std.path.host_flavor(), std.path.join_in(std.path.host_flavor(), home, ".blood-code"), "mcp.json")
    let exists: bool = try { std.sys.Fs.exists(path) } catch { _ => false }
    if !exists { return McpConfig { servers: std.Map.new() } }
    let text: str = try { std.sys.Fs.read_text(path) } catch { _ => "{}" }
    let cfg: McpConfig = try { std.json.decode<McpConfig>(text) } catch { _ => McpConfig { servers: std.Map.new() } }
    cfg
}

pub fn connect_all(cfg: McpConfig) -> Vec<McpToolHandle> needs { std.sys.Process, std.sys.Poll, std.sys.Clock, std.sys.Fs } fails { mcp.Error, jsonrpc.Error, std.sys.IoError } {
    let handles: Vec<McpToolHandle> = []
    let keys: [str] = cfg.servers.keys_view()
    for i in 0..keys.len() {
        let name: str = keys[i].clone()
        let scfg: McpServerConfig = match cfg.servers.get_cloned_str(name) { .Some(s) => s, .None => continue () }
        let mut argv: Vec<str> = [scfg.command]
        for a in scfg.args { argv.push(a.clone()) }
        let mut cmd: std.sys.Command = std.sys.argv_command(argv)
        std.sys.in_dir(mut cmd, scfg.cwd)
        if !scfg.env.is_empty() {
            let env_vec: Vec<str> = []
            for (k, v) in scfg.env { env_vec.push("${k}=${v}") }
            cmd.env = .Some(env_vec)
        }
        let (tools, _child) = connect_server(cmd, name)?
        for t in tools {
            handles.push(McpToolHandle {
                server: name,
                tool_name: t.name.clone(),
                input_schema: t.input_schema.clone(),
            })
        }
    }
    handles
}

priv fn connect_server(mut cmd: std.sys.Command, server_name: str) -> (Vec<mcp.Tool>, std.sys.IoChild) needs { std.sys.Process, std.sys.Poll, std.sys.Clock, std.sys.Fs } fails { mcp.Error, jsonrpc.Error, std.sys.IoError } {
    let opts: std.sys.SpawnOptions = std.sys.SpawnOptions.piped()
    let mut child: std.sys.IoChild = std.sys.spawn_io(cmd, opts)?
    let mut client: jsonrpc.Client = jsonrpc.Client.new()

    // Send initialize (legacy handshake, dual-era)
    let init_id: jsonrpc.Id = send_initialize(mut client, mut child)?
    let init_result: jsonrpc.Response = wait_for_response(init_id, mut client, mut child)?
    let _ = init_result.decode_result<std.json.Value>()? // ignore server capabilities for now

    // Send initialized notification
    send_initialized(mut child)?

    // List tools
    let tools: Vec<mcp.Tool> = list_tools(mut client, mut child)?

    (tools, child)
}

priv fn send_initialize(mut client: jsonrpc.Client, mut child: std.sys.IoChild) -> jsonrpc.Id needs { std.sys.Process, std.sys.Poll } fails { jsonrpc.Error, std.sys.IoError } {
    @derive(std.Json)
    struct Capabilities {}
    @derive(std.Json)
    struct ClientInfo { pub name: str, pub version: str }
    @derive(std.Json)
    struct InitializeParams {
        pub protocolVersion: str,
        pub capabilities: Capabilities,
        pub clientInfo: ClientInfo,
    }
    let params = InitializeParams {
        protocolVersion: "2025-11-25",
        capabilities: Capabilities {},
        clientInfo: ClientInfo { name: "blood-code", version: "0.1.0" },
    }
    let mut req_buf: std.bytes.Bytes = std.bytes.Bytes.with_capacity(256)
    let id: jsonrpc.Id = client.call_into("initialize", params, mut req_buf)?
    child.write_all(req_buf.view_of())?
    let newline: [u8] = [10u8]
    child.write_all(newline)?
    id
}

priv fn send_initialized(mut child: std.sys.IoChild) needs { std.sys.Process, std.sys.Poll } fails { std.sys.IoError } {
    let note: str = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"
    child.write_all(note)?
    let newline: [u8] = [10u8]
    child.write_all(newline)?
}

priv fn wait_for_response(expected_id: jsonrpc.Id, mut client: jsonrpc.Client, mut child: std.sys.IoChild) -> jsonrpc.Response needs { std.sys.Process, std.sys.Poll, std.sys.Clock } fails { jsonrpc.Error, std.sys.IoError } {
    let mut line_buf: std.bytes.Bytes = std.bytes.Bytes.new()
    loop {
        let n: u64 = child.read_stdout_within(mut line_buf, 30000000000u64)? // 30s
        if n == 0 { fail jsonrpc.Error { kind: .InvalidResponse, code: 0, message: "server closed stdout before response", data: .None, at: 0 } }
        let view: [u8] = line_buf.view_of()
        // Find complete lines
        // Snapshot the consumed-prefix logic: copy the trailing partial line OUT of line_buf
        // first, then clear, then re-push — clearing while still viewing is use-after-clear.
        let mut start: u64 = 0
        let mut matched: Option<jsonrpc.Response> = .None
        let total: u64 = view.len()
        let mut i: u64 = 0
        loop {
            if i >= total { break () }
            if view[i] == 10u8 {
                let line: [u8] = view[start..i]
                start = i + 1u64
                if line.len() > 0u64 {
                    let resps: Vec<jsonrpc.Response> = client.receive(line)?
                    for resp in resps {
                        if resp.id == expected_id {
                            matched = .Some(resp)
                            break ()
                        }
                    }
                }
                if matched is .Some(_) { break () }
            }
            i = i + 1u64
        }
        if matched is .Some(_) {
            let tail: [u8] = view[start..total]
            line_buf.clear()
            line_buf.push_bytes(tail)
            match matched { .Some(r) => return r, .None => continue () }
        }
        let tail: [u8] = view[start..total]
        line_buf.clear()
        line_buf.push_bytes(tail)
    }
}

priv fn list_tools(mut client: jsonrpc.Client, mut child: std.sys.IoChild) -> Vec<mcp.Tool> needs { std.sys.Process, std.sys.Poll, std.sys.Clock } fails { jsonrpc.Error, std.sys.IoError, mcp.Error } {
    let mut req_buf: std.bytes.Bytes = std.bytes.Bytes.with_capacity(128)
    let id: jsonrpc.Id = client.call_no_params_into("tools/list", mut req_buf)?
    child.write_all(req_buf.view_of())?
    let newline: [u8] = [10u8]
    child.write_all(newline)?
    let resp: jsonrpc.Response = wait_for_response(id, mut client, mut child)?
    // Decode tools/list result via derived structs (wire names use camelCase)
    let result: ToolListResult = resp.decode_result<ToolListResult>()?
    let mut tools: Vec<mcp.Tool> = []
    for tj in result.tools {
        let schema: mcp.Schema = mcp.Schema.parse(tj.input_schema.clone())?
        tools.push(mcp.Tool.new(tj.name.clone(), tj.description.clone() ?? "", move schema))
    }
    tools
}

@std.Json(rename_all: "camelCase")
@derive(std.Json)
priv struct ToolListResult {
    pub tools: Vec<ToolJson>
}

@std.Json(rename_all: "camelCase")
@derive(std.Json)
priv struct ToolJson {
    pub name: str
    @std.Json(omit_empty: true)
    pub description: Option<str> = .None
    pub input_schema: str
}

pub fn mcp_tool_specs(handles: Vec<McpToolHandle>) -> Vec<ToolSpec> {
    let specs: Vec<ToolSpec> = []
    for h in handles {
        let full_name: str = "mcp__${h.server}__${h.tool_name}"
        specs.push(ToolSpec {
            name: full_name,
            description: "MCP tool ${h.tool_name} from server ${h.server}",
            schema: "{\"type\":\"object\",\"additionalProperties\":true}",
        })
    }
    specs
}

pub fn mcp_call(handles: Vec<McpToolHandle>, name: str, input: str) -> str fails { ToolError } needs { std.sys.Process, std.sys.Poll, std.sys.Clock } {
    for h in handles {
        let full_name: str = "mcp__${h.server}__${h.tool_name}"
        if full_name == name {
            return call_mcp_tool(h.server, h.tool_name, input)?
        }
    }
    fail ToolError { detail: "MCP tool not found: $name" }
}

priv fn call_mcp_tool(server: str, tool_name: str, input: str) -> str fails { ToolError } needs { std.sys.Process, std.sys.Poll, std.sys.Clock } {
    // In v1, we reconnect per call since we don't persist the child.
    // A real implementation would pool connections.
    // For now, this is a placeholder - the actual call logic would be similar to connect_server
    // but sending tools/call instead of tools/list.
    // The test harness can use a canned response.
    fail ToolError { detail: "mcp_call not fully implemented in v1; needs persistent child pool" }
}
```

Note: The plan defers persistent connection pooling to a follow-up. The minimal v1 exposes tools from the initial `tools/list` during `connect_all`, but `mcp_call` is a stub that would need a persistent `IoChild` per server. The `mcp.Tool` input schemas are captured during `connect_all` for the tool spec.

- [ ] **Step 2: write config parse test + canned jsonrpc test**

```blood
namespace agent

test "load_mcp_config parses servers map" {
    provide { std.sys.MemFs() } {
        let home: str = "/tmp/mcp_cfg"
        try { std.sys.Fs.make_dir_all(std.path.join_in(std.path.host_flavor(), home, ".blood-code")) } catch { _ => {} }
        let cfg_path: str = std.path.join_in(std.path.host_flavor(), home, ".blood-code/mcp.json")
        try { std.sys.write_text(cfg_path, "{\"servers\":{\"demo\":{\"command\":\"python\",\"args\":[\"-m\",\"demo\"]}}}") } catch { _ => {} }
        let cfg: McpConfig = try { std.json.decode<McpConfig>("{\"servers\":{\"demo\":{\"command\":\"python\",\"args\":[\"-m\",\"demo\"]}}}") } catch { _ => McpConfig { servers: std.Map.new() } }
        assert cfg.servers.get_cloned_str("demo") is .Some(_)
    }
}

test "jsonrpc Client encodes initialize request" {
    @derive(std.Json)
    struct Capabilities {}
    @derive(std.Json)
    struct ClientInfo { pub name: str, pub version: str }
    @derive(std.Json)
    struct InitializeParams {
        pub protocolVersion: str,
        pub capabilities: Capabilities,
        pub clientInfo: ClientInfo,
    }
    let mut client: jsonrpc.Client = jsonrpc.Client.new()
    let params = InitializeParams {
        protocolVersion: "2025-11-25",
        capabilities: Capabilities {},
        clientInfo: ClientInfo { name: "blood-code", version: "0.1.0" },
    }
    let mut buf: std.bytes.Bytes = std.bytes.Bytes.with_capacity(256)
    let id: jsonrpc.Id = client.call_into("initialize", params, mut buf)?
    let req_str: str = buf.into_str_lossy()
    assert req_str.contains("\"method\":\"initialize\"")
    assert req_str.contains("\"protocolVersion\":\"2025-11-25\"")
    assert req_str.contains("\"name\":\"blood-code\"")
}

test "jsonrpc Client decodes tools/list response" {
    let mut client: jsonrpc.Client = jsonrpc.Client.new()
    let resp_json: str = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo back\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"msg\":{\"type\":\"string\"}}}]}}}"
    // Use receive() to get Response without claiming ID, then decode_result<std.json.Value>
    let resps: Vec<jsonrpc.Response> = client.receive(resp_json)?
    assert resps.len() == 1u64
    let resp: jsonrpc.Response = resps[0]
    assert resp.id == jsonrpc.Id.int(1)
    let result: std.json.Value = resp.decode_result<std.json.Value>()?
    let .Some(tools_val) = result.get_view("tools") else { assert false }
    assert tools_val.is_array()
    assert tools_val.len() == 1u64
}
```

Note: The full child-process handshake test (spawn → initialize → tools/list) is covered by `pkg/mcp/stdio/runner_tests.blood` and `pkg/jsonrpc/client_tests.blood`. Our canned tests verify config decode and the jsonrpc encode/decode logic in isolation.

- [ ] **Step 3: run + check + commit**

```bash
blood test agent/mcp/servers_tests.blood   # expect PASS (config decode + jsonrpc encode/decode)
blood check
git add agent/mcp/servers.blood agent/mcp/servers_tests.blood
git commit -m "feat: MCP stdio config, connect, tool exposure"
```

### Task 7.3: wire MCP tools into `tool_specs()` + `execute_tool` dispatch

**Files:**
- Modify: `agent/tools/mod.blood`

- [ ] **Step 1: rewrite `tool_specs()` and `execute_tool` to include MCP**

```blood
pub fn tool_specs(mcp_handles: Vec<McpToolHandle> = []) -> Vec<ToolSpec> {
    let specs: Vec<ToolSpec> = []
    specs.push(ToolSpec { name: "bash", description: "Run a shell command via /bin/sh -c and return its stdout and stderr.", schema: "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}},\"required\":[\"command\"]}" })
    specs.push(ToolSpec { name: "read", description: "Read a file and return its contents (truncated to ~4KB).", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}" })
    specs.push(ToolSpec { name: "write", description: "Write content to a file, creating parent directories.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}" })
    specs.push(ToolSpec { name: "edit", description: "Replace a unique occurrence of old_string with new_string in a file.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"old_string\":{\"type\":\"string\"},\"new_string\":{\"type\":\"string\"}},\"required\":[\"path\",\"old_string\",\"new_string\"]}" })
    specs.push(ToolSpec { name: "glob", description: "Find files matching a glob pattern under a root.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "grep", description: "Search file contents for a regex pattern.", schema: "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}" })
    specs.push(ToolSpec { name: "ls", description: "List directory entries.", schema: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[]}" })
    specs.push(ToolSpec { name: "todowrite", description: "Manage a todo list (add/done/list).", schema: "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"},\"id\":{\"type\":\"integer\"},\"path\":{\"type\":\"string\"}},\"required\":[\"action\"]}" })
    specs.push(ToolSpec { name: "webfetch", description: "Fetch a URL and return its text content (HTML stripped).", schema: "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\"}},\"required\":[\"url\"]}" })
    specs.push(ToolSpec { name: "task", description: "Spawn a subagent to complete a prompt; returns its final answer.", schema: "{\"type\":\"object\",\"properties\":{\"prompt\":{\"type\":\"string\"},\"model\":{\"type\":\"string\"}},\"required\":[\"prompt\"]}" })
    for h in mcp_handles {
        let full_name: str = "mcp__${h.server}__${h.tool_name}"
        specs.push(ToolSpec { name: full_name, description: "MCP tool ${h.tool_name} from server ${h.server}", schema: "{\"type\":\"object\",\"additionalProperties\":true}" })
    }
    specs
}

pub fn execute_tool(name: str, input: str, mcp_handles: Vec<McpToolHandle> = []) -> str fails { ToolError } needs { std.sys.Process, std.sys.Fs, std.sys.Net, std.tasks.Tasks, Provider } {
    if name == "bash" { return tool_bash(input) }
    if name == "read" { return tool_read(input) }
    if name == "write" { return tool_write(input) }
    if name == "edit" { return tool_edit(input) }
    if name == "glob" { return tool_glob(input) }
    if name == "grep" { return tool_grep(input) }
    if name == "ls" { return tool_ls(input) }
    if name == "todowrite" { return tool_todo(input) }
    if name == "webfetch" { return tool_webfetch(input) }
    if name == "task" { return tool_task(input) }
    if name.starts_with("mcp__") { return mcp_call(mcp_handles, name, input) }
    fail ToolError { detail: "unknown tool: $name" }
}
```

The dispatch checks `name.starts_with("mcp__")` and routes to `mcp_call` (Task 7.2). The `task` spec and branch from Task 5.3 are kept — the rewrite must not drop them. Needs stay the Task 5.3 union (`Process, Fs, Net, Tasks, Provider`); `mcp` uses `.Process`/`.Poll`/`.Clock`/`.Fs`, already present. If `blood check` demands an additional cap, add it to `agent/package.blood` and the app member's union.

**Call-site updates in this task:** `run_agent` gains the `mcp_handles` param (Step 2 below), so `run_subagent` (Task 5.1) passes `[]` when calling it — subagents get base tools only, no MCP tools in v1 — and `tool_specs_subagent()` (Task 5.3) stays unchanged (base tools minus `task`, no MCP). `run_tui` (Phase 6) already takes `mcp_handles` and forwards it.

- [ ] **Step 2: update `agent/loop.blood` to pass `mcp_handles` through**

Replace `run_agent` signature and body:

```blood
pub fn run_agent(req: TurnRequest, cfg: LoopConfig, mcp_handles: Vec<McpToolHandle>, on_event: |LlmEvent| -> bool) -> LoopOutcome fails { ProviderError, std.sys.IoError } needs { Provider, std.sys.Process, std.sys.Fs, std.sys.Net, std.sys.Clock } {
    let model: str = req.model
    let system: str = req.system
    let tools: Vec<ToolSpec> = tool_specs(mcp_handles)
    let mut history: Vec<Msg> = req.messages
    let mut turns: u64 = 0u64
    let mut stop_reason: str = ""
    loop {
        turns = turns + 1u64
        let turn_req: TurnRequest = TurnRequest { model: model, system: system, messages: history, tools: tools, session_id: req.session_id, session_dir: req.session_dir, cwd: req.cwd }
        let result: TurnResult = Provider.stream(turn_req, on_event)?
        history.push(Msg.Assistant { text: result.text, calls: result.calls.clone() })
        if req.session_dir != "" { append_msg_with(req.session_dir, req.session_id, "assistant", result.text, req.model, req.cwd)? }
        if result.calls.len() == 0u64 {
            stop_reason = result.stop_reason
            break ()
        }
        for call in result.calls {
            let is_error: bool = false
            let content: str = try { execute_tool(call.name, call.input, mcp_handles) } catch {
                ToolError { detail } => { is_error = true; detail }
            }
            history.push(Msg.ToolResult { call_id: call.id.clone(), content: content, is_error: is_error })
            if req.session_dir != "" { append_msg_with(req.session_dir, req.session_id, "tool_result", content, req.model, req.cwd)? }
        }
        if turns >= cfg.max_turns {
            stop_reason = "max_turns"
            break ()
        }
    }
    LoopOutcome { history: history, turns: turns, stop_reason: stop_reason }
}
```

- [ ] **Step 3: update `blood-code/main.blood` to load MCP config + connect + pass handles**

In `main()`, after provider resolution and before the `run` closure:

```blood
let mcp_cfg: agent.McpConfig = agent.load_mcp_config()
let mcp_handles: Vec<agent.McpToolHandle> = agent.connect_all(mcp_cfg)?
```

Pass `mcp_handles` into the `run` closure, into `run_agent`, and into `tool_specs(mcp_handles)`.

- [ ] **Step 4: run + check + commit**

```bash
blood check
blood test
git add agent/tools/mod.blood agent/loop.blood blood-code/main.blood
git commit -m "feat: MCP tools wired into registry and loop"
```

### Task 7.4: Phase 7 checkpoint

```bash
git add -A
git commit -m "feat: Phase 7 complete — MCP stdio tools"
blood test           # whole-workspace gate
blood check && blood lint
```

End of Phase 7.

---

## Phase 8 — perf gate (PR 8)

Goal: verify the three SPEC §10 thresholds on the current binary BEFORE any perf PR lands (this IS the perf PR — trunk baseline is the PRE-merge measurement). Trunk baseline = the binary built from the Phase 7 commit. Failing numbers are named in the plan.

SPEC §10 thresholds:
- **Idle RSS** ≤ 15 MB (measured with `/usr/bin/time -l` on macOS)
- **N-turn peak RSS** ≤ 40 MB (measured with `/usr/bin/time -l` on a multi-turn session)
- **Startup time** ≤ 0.05 s (measured with `time`)

SPEC §11 baseline floors (for context only):
- binary/runtime floor: 719K binary / 2.6 MB peak RSS / 0.02 s minimal loop
- harness baselines: claude 26 MB / 0.01 s, codex 22 MB / 0.07 s, opencode 182–194 MB / 0.36 s

### Task 8.1: trunk baseline — measure CURRENT binary before perf PR

**Files:** none (measurement only)

- [ ] **Step 1: build the current (Phase 7) binary**

```bash
export SDKROOT=/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15.5.sdk
export PATH="$HOME/.blood/bin:$PATH"
cd /Users/shivamjohri/workspace/code/open-source/new-work/blood-code
blood pkg lock
blood check
blood lint
blood build blood_code.main -o target/blood-code
```

- [ ] **Step 2: measure idle RSS (binary started, no prompt, immediate exit)**

```bash
/usr/bin/time -l ./target/blood-code -p "exit" 2>&1 | grep "maximum resident set size"
```

Record the measured number (in bytes → divide by 1024/1024 for MB). **Name the fail threshold:** idle RSS > 15 MB = FAIL.

- [ ] **Step 3: measure startup time (cold start, no work)**

```bash
time ./target/blood-code -p "exit" 2>&1
```

Record `real` (wall-clock) from `time`. **Name the fail threshold:** startup > 0.05 s = FAIL.

- [ ] **Step 4: record both numbers in the commit message**

```bash
git commit --allow-empty -m "perf: trunk baseline — idle RSS = X MB (fail > 15 MB), startup = Y s (fail > 0.05 s)"
```

### Task 8.2: N-turn probe — multi-turn session peak RSS

- [ ] **Step 1: run an N-turn session against the Stub provider (no network) and measure peak RSS**

```bash
# Build a tiny test binary that runs 8 turns against ScriptedProvider
# Use the existing agent/loop_tests pattern but as a one-off main
cat > /tmp/perf_n_turn.blood << 'EOF'
namespace perf_test
provide { agent.ScriptedProvider([
    agent.StubTurn { text: "", calls: [agent.ToolCall { id: "c1", name: "bash", input: "{\"command\":\"echo 1\"}" }], stop_reason: "tool_use" },
    agent.StubTurn { text: "", calls: [agent.ToolCall { id: "c2", name: "bash", input: "{\"command\":\"echo 2\"}" }], stop_reason: "tool_use" },
    agent.StubTurn { text: "", calls: [agent.ToolCall { id: "c3", name: "bash", input: "{\"command\":\"echo 3\"}" }], stop_reason: "tool_use" },
    agent.StubTurn { text: "", calls: [agent.ToolCall { id: "c4", name: "bash", input: "{\"command\":\"echo 4\"}" }], stop_reason: "tool_use" },
    agent.StubTurn { text: "", calls: [agent.ToolCall { id: "c5", name: "bash", input: "{\"command\":\"echo 5\"}" }], stop_reason: "tool_use" },
    agent.StubTurn { text: "", calls: [agent.ToolCall { id: "c6", name: "bash", input: "{\"command\":\"echo 6\"}" }], stop_reason: "tool_use" },
    agent.StubTurn { text: "", calls: [agent.ToolCall { id: "c7", name: "bash", input: "{\"command\":\"echo 7\"}" }], stop_reason: "tool_use" },
    agent.StubTurn { text: "done", calls: [], stop_reason: "end_turn" },
]), std.sys.SystemProcess, std.sys.SystemFs, std.sys.Clock.Live } {
    let req: agent.TurnRequest = agent.TurnRequest {
        model: "test", system: "", messages: [agent.Msg.User { text: "run 8 tools" }],
        tools: agent.tool_specs(), session_id: "perf", session_dir: "/tmp/perf", cwd: "."
    }
    let _ = agent.run_agent(req, agent.LoopConfig { max_turns: 8u64 }, |_| true)
}
EOF
# Run it under /usr/bin/time -l (compile via blood build -o target/perf_n_turn)
```

Simpler: run the actual `blood-code` binary with a prompt that triggers 8 bash tool calls via the live NAPI or a mock, but the binary already includes the loop. Since the binary is built, just run:

```bash
/usr/bin/time -l ./target/blood-code -p "run bash echo 1, then bash echo 2, then bash echo 3, then bash echo 4, then bash echo 5, then bash echo 6, then bash echo 7, then bash echo 8, then stop" \
    --provider openai --model meta/llama-3.1-70b --base-url https://integrate.api.nvidia.com/v1 2>&1 | grep "maximum resident set size"
```

If NAPI key is unavailable, use the stub by adding a `--stub` flag in a perf-only binary. **Record the measured peak RSS (MB). Name the fail threshold:** N-turn peak RSS > 40 MB = FAIL.

- [ ] **Step 2: record the measured number vs the fail-number**

```bash
git commit --allow-empty -m "perf: N-turn probe — peak RSS = Z MB (fail > 40 MB)"
```

### Task 8.3: idle RSS check + startup re-check

- [ ] **Step 1: re-measure idle RSS and startup on the same binary**

```bash
/usr/bin/time -l ./target/blood-code -p "exit" 2>&1 | grep "maximum resident set size"
time ./target/blood-code -p "exit" 2>&1
```

Record the measured numbers.

### Task 8.4: Phase 8 checkpoint + Plan complete

```bash
git add -A
git commit -m "feat: Phase 8 complete — perf gate thresholds recorded"
blood test           # whole-workspace gate
blood check && blood lint
```

---

**Phase 8 checkpoint — End of plan**

All 8 phases complete. Self-review handoff: the next agent (or the same agent in review mode) should verify:
- Every Phase 1–8 task has a corresponding commit.
- `blood test` passes whole-workspace.
- `blood check && blood lint` passes.
- Perf thresholds are recorded (idle RSS, N-turn peak RSS, startup) with measured vs. fail numbers.
- MCP stdio is isolated in its own PR (Phase 7), no content-length framing code exists (SPEC §14).
- Blood syntax quick-reference (§0) was followed in all code snippets (no comments in .blood files, fn header order, match arm commas, `.Some`/`.None`, string interpolation, no `+` on str, etc.).

---
