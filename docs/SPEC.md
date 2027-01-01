# blood-code SPEC

Status: design approved-in-principle, pending operator review of this file.
Date: 2026-12-30. Compiler pin: Blood 0.0.27 (`toolchain: "0.0.27"`).

## 1. Goal and non-goals

Goal: a daily-driver terminal coding agent written in Blood. Native binary, no JS runtime, target <=15 MB idle RSS and <=0.05 s startup (measured baselines: Codex 22 MB / 0.07 s, Claude Code 26 MB / 0.01 s, OpenCode 182-194 MB / 0.36 s). Providers: Anthropic, OpenRouter, generic OpenAI-compatible (covers NVIDIA NAPI, Ollama, vLLM). Full Claude-Code/OpenCode tool set, session persistence with compaction, subagents, MCP stdio, plain-then-TUI interface.

Non-goals for v1: Windows (experimental in Blood 0.x), MCP HTTP/SSE transports (stdio only), Bedrock/Vertex, plugin system, web UI.

## 2. Architecture

One normalized internal event stream; N provider adapters translate each API's SSE shape into it. The agent loop is provider-agnostic.

```
CLI (input, render) -> AgentLoop -> Provider trait -> HTTPS SSE -> Adapter -> LlmEvent enum
                       |                                                          |
                   ToolRegistry <- ToolExecute <- tool_use events <---------------+
                       |
        sessions (JSONL) / subagents (scoped tasks) / MCP (stdio child)
```

`LlmEvent`: MessageStart | TextDelta | ToolUseStart {id, name} | ToolInputJson | ToolUseStop | MessageDelta {stop_reason} | Usage | MessageStop | Error.

Providers implement a Blood trait: build request, open stream, translate events. Adding a provider is one adapter file; loop code never changes. Loop is single-threaded structured concurrency; subagents nest as scoped tasks. `--no-tui` plain renderer is the permanent fallback path.

## 3. Codebase structure

Workspace, two members (mirrors Blood repo's pkg/ + apps/ style; library tests standalone; TUI PR touches only the app member):

```
blood-code/
  workspace.blood            members: ["agent", "blood-code"]; grants for http/tls chain
  agent/                     library package, no main
    package.blood            deps: http (Blood tag), grants: via ["http","tls"] caps [.Fs]
    loop.blood               the agent loop; turn control, max-turns, cancellation
    events.blood             LlmEvent enum + normalization
    providers/
      anthropic.blood        Messages API, x-api-key, Anthropic SSE shape
      openai.blood           OpenAI-compat chat/completions SSE (OpenRouter, NAPI, Ollama)
      registry.blood         provider/model selection, auth from env/config
    tools/
      mod.blood              Tool trait + static registry (name -> schema -> execute)
      bash.blood read.blood write.blood edit.blood glob.blood grep.blood
      ls.blood webfetch.blood todo.blood task.blood
    sessions/
      log.blood              JSONL append-only session log
      compact.blood          history compaction via one LLM summary call
      context.blood          AGENTS.md/CLAUDE.md project-context loading
    subagents.blood          nested loop as scoped task; CancelToken propagation
    mcp/
      framing.blood          JSON-RPC 2.0 over stdio (content-length framing)
      client.blood           initialize / tools/list / call; mcp__server__tool exposure
    *_tests.blood            per-area tests; provider adapters tested on recorded SSE fixtures
  blood-code/                CLI app package
    package.blood            entry: blood_code.main; dep: agent; later dep: tui/terminal
    main.blood               arg parsing, wiring, provide layers
    render/plain.blood       ANSI streaming renderer (ships first, stays forever)
    render/tui.blood         pkg/tui rich interface (final PR)
```

Visibility per Blood repo convention: `pub` on exported items, `priv` on hidden ones. No comments in source (garden rule 5); no markdown in either member except this SPEC.md and PLAN.md at the workspace root.

## 4. Providers

- anthropic: `https://api.anthropic.com/v1/messages`, `x-api-key`, Anthropic streaming SSE (content_block_* events).
- openai-compat: `POST {base}/chat/completions`, `Authorization: Bearer`, OpenAI SSE shape (`data: {...}`, `data: [DONE]`, tool_calls deltas). base_url + key from env/flags/config. Instances: OpenRouter (`https://openrouter.ai/api/v1`, plus HTTP-Referer title header), NVIDIA NAPI (`https://integrate.api.nvidia.com/v1`, key from `NVIDIA_API_KEY`), Ollama/vLLM local.
- Selection: `--provider`, `--model`, `--base-url` flags; env `ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`, `NVIDIA_API_KEY`/`OPENAI_API_KEY`; optional config `~/.blood-code/config.blood` (data-in-Blood). Credentials never live in the repo; if the project is git-initialized, config files are gitignored.
- HTTPS: native `pkg/tls` with `std.sys.TlsRoots` (macOS Security.framework). Unaudited — see ceilings.

## 5. Tools

Static compile-time registry (no runtime dispatch tables). Tool = name, JSON input schema (emitted to provider), execute fn returning captured output truncated to ~4 KB.

| Tool | Notes |
|---|---|
| bash | `std.sys.Process`, captured stdout/stderr, timeout, truncation (PoC-proven path) |
| read / write / edit | `std.sys.Fs`; edit = exact-string replace with uniqueness check |
| glob / grep / ls | native over `Fs` (walk_dir + read), no rg subprocess |
| webfetch | Net GET + `pkg/html` -> text; injection surface recorded in ceilings |
| todowrite | state file in session dir |
| task | subagent spawn (section 7) |
| mcp__server__tool | dynamic, from connected MCP servers (section 8) |

web_search: RivalSearch MCP primary, Jina/Exa REST fallbacks; query + max_results + backend params; returns ranked results with snippets. Loop ends on `end_turn`/no-tool-use or max turns.

## 6. Sessions and context

JSONL append-only per session: `~/.blood-code/sessions/<id>.jsonl` (messages, tool results, todo state). `--resume [id]`, `--continue` (latest session in cwd). Compaction: when history crosses a token budget, summarize older turns with one LLM call into a single context message. Project context: walk up from cwd loading `AGENTS.md`/`CLAUDE.md` at session start.

## 7. Subagents

`task` tool spawns a nested agent loop as a scoped Blood task (`fork` + `scope`): own history, own tool subset (no recursive `task` by default), result joined back as the tool result. Cancellation propagates via `CancelToken`. Tests run on `Tasks.Deterministic` so races are reproducible.

## 8. MCP stdio

Spawn server via `Process.spawn_io` (pipes proven in PoC). JSON-RPC 2.0 over stdin/stdout with content-length framing (`std.json.Framer` handles chunked input). Flow: `initialize` -> `tools/list` -> expose as `mcp__server__tool`; calls proxy through the same tool registry. Server list: `~/.blood-code/mcp.blood`. Least-proven surface in v1; own PR with a canned-server test (a Blood or python stdio server emitting fixture responses).

## 9. UI

Two stages inside v1. Stage 1 (early PR): plain ANSI streaming output — the PoC-proven path, permanent `--no-tui` mode. Stage 2 (final PR): `pkg/tui` rich interface (streaming markdown, tool panels, input box, session picker), app member only. First app PR verifies `blood pkg add tui` builds and renders before any TUI work lands.

## 10. Verification strategy

Two layers, both required per PR:

- Deterministic: `blood check` + `blood test` green; provider adapters tested against recorded SSE fixtures (no network); loop/tool/session tests use Blood service swapping (`provide { MemFs }` etc.); MCP tested against a canned stdio server. Fresh mock server per run (stateful-mock trap, see LESSONS.md).
- Live (real surface): driven against NVIDIA NAPI over HTTPS with `NVIDIA_API_KEY` — a real endpoint that simultaneously exercises pkg/tls, the OpenAI-compat adapter, and a real tool-calling loop. Pass predicate per live run: one-shot prompt -> model emits tool_use -> tool executes locally -> result fed back -> final text answer -> clean exit 0. Model choice: a NAPI model with tool-calling support, probed at verification time (availability and tool support change; the probe is part of the run, not an assumption). Mock-based e2e remains as the regression harness; NAPI live runs are the acceptance gate.

Perf gate: idle RSS <=15 MB and a long-session probe (N turns against NAPI or mock) peak RSS <=40 MB; trunk baseline measured before the perf PR; failing number named in the plan.

## 11. Proven ceilings (empirical, 2026-12-30, this machine)

| Fact | Evidence |
|---|---|
| Plain-HTTP streaming SSE + tool loop end-to-end | PoC reproduced by orchestrator: streamed text, 2 POSTs (bash tool ran, result fed back), clean exit |
| `pkg/http` consumable as external dep | `blood pkg add http` + lock worked in PoC build |
| Process spawn + captured pipes + bash execution | PoC binary executed echo through the loop |
| `std.json` parsing; incremental `Framer` exists | PoC tool-input parsing; repo source |
| Binary/runtime floor: 719K binary, 2.6 MB peak RSS, 0.02 s minimal loop | `/usr/bin/time -l` measurements |
| Fast incremental check/build on this machine | PoC iteration; requires SDKROOT pin (section 13) |
| Harness baselines to beat | claude 26 MB/0.01s, codex 22 MB/0.07s, opencode 182-194 MB/0.36s, node 46 MB, bun 3 MB |

## 12. Unproven ceilings (plan must verify, in this order)

| Ceiling | How the plan proves it |
|---|---|
| `pkg/tls` against a real HTTPS endpoint (unaudited crypto) | Live NAPI run in the first provider PR; failure fallback decision recorded before tool work lands |
| OpenAI-compat SSE event shapes (incl. tool_calls deltas) | Adapter tests vs recorded NAPI/OpenRouter fixtures + live run |
| Anthropic SSE shape (content_block_* incl. block-start text — PoC bug) | Fixture tests + live run once an Anthropic key exists; NAPI live runs do NOT cover this adapter |
| `pkg/tui` consumable and renders at speed | `blood pkg add tui` build probe PR before TUI work |
| MCP stdio JSON-RPC in Blood | Canned-server test PR |
| Long-session memory growth + compaction correctness | Perf PR: N-turn probe, peak RSS vs 40 MB fail-number |
| `pkg/html` -> text for webfetch; grep perf on big trees | Tool PR tests + one live walk of a real repo |
| Subagent concurrency under `PoolTasks` (threads, not fibers) | Deterministic engine proves logic; one live parallel-subagent run proves threads |
| NAPI model tool-support availability | Probe at verification time; model choice is a runtime fact, not a spec fact |

## 13. Known Blood gaps to fix in early PRs

- Text delivered via `content_block_start` (not a delta) is not printed — PoC bug, reproduced.
- `HttpStream` linear-consumption discipline: `close()` exactly once, `abort()` on non-terminal paths, `errdefer` for exit paths (PoC worker findings).
- `str.push` takes char/str not u8 — use `push_byte` for raw bytes.
- `http.Tls`/`http.HostLookup` have no default layer — provide `TlsNone`/`LiteralLookup` for tests, real layers for production.
- macOS build requires `SDKROOT` pinned to Xcode 15.5 SDK (clang 17 cannot parse macOS 27 CLT SDK `arm64e.x1` entries). Documented in operator memory; build scripts in the plan export it.

## 14. Risks

- Pre-alpha, zero back-compat: pin `toolchain: "0.0.27"`; expect breakage on upgrade; `blood rewrite` available.
- TLS unaudited: personal-harness threat model (own prompts/code to chosen providers); revisit before distribution.
- MCP and TUI are the least-exercised Blood library surfaces; both are isolated in their own PRs so failure stays contained.
- webfetch prompt-injection surface: fetched content is data, never instructions (same rule the Blood repo applies to issues).