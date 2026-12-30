<div align="center">

<img src="docs/assets/blood-code.svg" alt="blood-code" width="420">

**A terminal coding agent, written in Blood.**

[Repository](https://github.com/Shivamjohri247/blood-code) · [Get started](#get-started) · [SPEC](SPEC.md) · [Issues](https://github.com/Shivamjohri247/blood-code/issues)

</div>

> [!NOTE]
> blood-code is pre-release (0.1.0, unreleased) and targets the Blood 0.0.27 toolchain. See `SPEC.md` for the product spec and `PLAN.md` for the implementation plan.

blood-code is a daily-driver terminal coding agent. It is a native binary with no JavaScript runtime, and it talks to Anthropic and any OpenAI-compatible provider (OpenRouter, NVIDIA NAPI, Ollama, vLLM). It keeps a normalized internal event stream, so the agent loop is provider-agnostic: adding a provider is one adapter file.

## Get started

Run these commands in a terminal:

```sh
blood pkg lock
blood build blood_code.main -o target/blood-code
./target/blood-code "your prompt here"
```

`blood pkg lock` resolves dependencies, `blood build` compiles the CLI app (`blood_code.main`), and the resulting binary reads a prompt from its argument. Use `--no-tui` for the plain ANSI renderer, which is the permanent fallback path.

## Examples

### One-shot prompt

```sh
./target/blood-code "explain what this repository does"
```

The agent streams its answer to the terminal and exits.

### A tool-using run

```sh
./target/blood-code "find where HTTP requests are made and list the files"
```

The model emits a tool call (grep/glob/read), blood-code runs it locally, feeds the result back, and returns a final answer. Bash, read, write, edit, glob, grep, ls, webfetch, and the todo/task tools are available.

### Resume a session

```sh
./target/blood-code --continue
./target/blood-code --resume <session-id>
```

Sessions are append-only JSONL logs under `~/.blood-code/sessions/`. `--continue` picks the latest session for the current working directory; `--resume <id>` reopens a specific one. History is compacted automatically once it crosses the token budget.

## Batteries included

### Providers

- **Anthropic** — Messages API, `x-api-key`, Anthropic streaming SSE (content-block events).
- **OpenAI-compatible** — `POST {base}/chat/completions` with `Authorization: Bearer`, OpenAI SSE shape. Covers OpenRouter (with the HTTP-Referer title header), NVIDIA NAPI (`NVIDIA_API_KEY`), and local Ollama/vLLM.
- Selection via `--provider`, `--model`, `--base-url` flags and `ANTHROPIC_API_KEY` / `OPENROUTER_API_KEY` / `NVIDIA_API_KEY` / `OPENAI_API_KEY` env vars; optional config in `~/.blood-code/config.json`. Credentials never live in the repo.

### Tools

A static compile-time registry: each tool declares a name, a JSON input schema (sent to the provider), and an execute function whose output is captured and truncated to about 4 KB.

| Tool | Notes |
|---|---|
| bash | Captured stdout/stderr via `std.sys.Process`, with timeout and truncation |
| read / write / edit | `std.sys.Fs`; edit is an exact-string replace with a uniqueness check |
| glob / grep / ls | Native over `Fs` (walk plus read), no `rg` subprocess |
| webfetch | Net GET plus HTML-to-text |
| todo | State file in the session directory |
| task | Spawns a scoped subagent (see below) |
| mcp__server__tool | Dynamic, from connected MCP servers |

### Sessions and context

Append-only JSONL per session (`~/.blood-code/sessions/<id>.jsonl`): messages, tool results, todo state. `--resume [id]` and `--continue` (latest session in the current directory). Compaction summarizes older turns with one LLM call once history crosses the token budget. Project context loads `AGENTS.md` / `CLAUDE.md` by walking up from the working directory at session start.

### Subagents

The `task` tool runs a nested agent loop as a scoped Blood task: its own history, its own tool subset (no recursive `task` by default), result joined back as the tool result. Cancellation propagates via a `CancelToken`. Deterministic task scheduling keeps races reproducible in tests.

### MCP (stdio)

MCP servers are spawned over stdio with newline-delimited JSON-RPC 2.0. Flow: `initialize`, then `tools/list`, exposing each as `mcp__server__tool`; calls proxy through the same tool registry. Server list lives in `~/.blood-code/mcp.json`. Stdio transport only.

### UI

Two stages. Stage 1: plain ANSI streaming output (ships first, permanent `--no-tui` mode). Stage 2: a richer `pkg/tui` interface with streaming markdown, tool panels, an input box, and a session picker. The first app pull request verifies that `blood pkg add tui` builds and renders before any TUI work lands.

## Repository

| Directory | Contents |
|---|---|
| `agent/` | Library package (no main): loop, events, providers, tools, sessions, subagents, MCP |
| `blood-code/` | CLI app package: `blood_code.main` entry, arg parsing, wiring, renderers |
| `docs/` | Tool-authoring guide (`docs/tools.md`) |
| `workspace.blood` | Two-member workspace (`agent`, `blood-code`), toolchain pin `0.0.27` |
| `SPEC.md` / `PLAN.md` | Product spec and implementation plan |

## Issues and license

Bug reports and ideas are welcome in [issues](https://github.com/Shivamjohri247/blood-code/issues). blood-code is [MIT licensed](LICENSE).
