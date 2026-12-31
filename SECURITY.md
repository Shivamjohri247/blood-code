# Security Policy

> [!WARNING]
> **blood-code is pre-release and its TLS is unaudited. Do not point it at untrusted workspaces or run it on untrusted input.**

## Report a vulnerability

Report it privately through [GitHub Security Advisories](https://github.com/Shivamjohri247/blood-code/security/advisories/new). Please don't open a public issue. Include:

- The component and commit (`git rev-parse HEAD`); there is no release yet.
- Your operating system and architecture.
- The smallest example that shows the problem, and what an attacker could do with it.

We'll acknowledge your report, work on a fix with you and agree when to make it public. Only the current `main` gets fixes.

## What's in scope

Anything in this repository. The parts that matter most:

- **Tool execution:** `agent/tools/` runs bash, read, write, edit, glob, grep, ls, webfetch and todo. Anything that lets a tool run outside its declared capabilities, escape the working directory it was given, or run a command the model was never shown is a vulnerability.
- **Prompt injection:** blood-code fetches untrusted content (web pages, files, MCP tool output, `AGENTS.md` / `CLAUDE.md`). Fetched content is data, never instructions. A path where fetched text reliably becomes a tool call or a shell command is a vulnerability, not a bug report.
- **Credentials:** API keys come from `ANTHROPIC_API_KEY` / `OPENROUTER_API_KEY` / `NVIDIA_API_KEY` / `OPENAI_API_KEY` and `~/.blood-code/config.json`. Any path that writes a key into the repo, a session log, a tool result, or a URL is a vulnerability.
- **Transport:** `pkg/tls` and `pkg/http` are unaudited (see below). Certificate-validation and downgrade bugs are the highest-value reports here.
- **Sessions and MCP:** `~/.blood-code/sessions/*.jsonl` is written unencrypted. MCP stdio servers are spawned as child processes; anything that lets a server escalate past its declared tool list is a vulnerability.

## What blood-code does and doesn't protect

- **The model is not a trust boundary.** blood-code shows the user what it is about to run and then runs it. A determined injection is a user-confirmation problem, not a sandbox. Reports that assume the model is hostile are still welcome, but say plainly what the guard is meant to stop.
- **Native code is trusted.** Blood `caps` limit a package only if that package's own `package.blood` sets it. They are not a sandbox, and they do not limit services a caller passes in.
- **Build cache:** don't use a `.blood/` folder that came with a repository you don't trust; delete it and let Blood rebuild it. This repo keeps `.blood/` out of Git.
- **Windows** support is experimental throughout Blood `0.x`; blood-code does not target it.

## Cryptography and TLS

These are early pre-alpha and nobody independent has audited them: `pkg/tls`, `pkg/tls/io` and `pkg/http/tls`, reached here through the provider adapters. Their APIs will change. `docs/SPEC.md` §14 records this as a known ceiling for the personal-harness threat model; it is to be revisited before any distribution.

For a production deployment, terminate TLS in front of blood-code with an audited proxy, or point it at a local provider (Ollama, vLLM) over loopback.

CI runs no constant-time or known-answer tests for these packages. That is not an audit.