# Repository Structure

This document describes the directory layout for blood-code and the rationale behind it.

## Top-Level Layout

```
blood-code/
├── agent/              # Agent core library (workspace member)
│   ├── tools/          # Built-in tool implementations
│   ├── providers/      # LLM provider adapters
│   ├── mcp/            # MCP protocol support
│   └── sessions/       # Session logging & resume
├── blood-code/         # CLI application (workspace member)
│   └── render/         # TUI / plain / format renderers
├── perf/               # Performance harnesses (workspace member)
│   └── light/          # Minimal startup probe
├── docs/               # Project documentation
│   ├── assets/         # Static assets (logos, diagrams)
│   ├── PLAN.md         # Implementation plan
│   ├── SPEC.md         # Product specification
│   └── LESSONS.md      # Hard-won lessons / ceiling ledger
├── workspace.blood     # Blood workspace manifest
├── package.lock        # Pinned dependency lockfile
├── Makefile            # Convenience targets
├── blood-lint.json     # Lint config
├── .gitignore
├── .github/            # CI workflows
├── README.md           # Project overview
├── CHANGELOG.md        # Release history
├── LICENSE
├── CONTRIBUTING.md
├── CODE_OF_CONDUCT.md
└── SECURITY.md
```

## Design Principles

1. **No stray root code folders**: Every code file lives inside a workspace member (`agent/`, `blood-code/`, `perf/`, `perf/light/`). Root contains only standard repo metadata.
2. **Blood 0.0.27 workspace**: `workspace.blood` lists all members; each member has `package.blood` with name, entry point, and deps. Module paths follow `member.path` convention.
3. **Two app members**: `agent` (library) and `blood-code` (CLI) are the product. `perf` and `perf/light` are internal harnesses.
4. **Docs consolidated**: PLAN.md, SPEC.md, LESSONS.md moved into `docs/` to declutter root. All cross-references updated.
5. **No behavior changes**: Pure refactor — all 106 tests pass unchanged; build commands and perf gates identical.

## Workspace Members

| Member | Package Name | Entry Point | Purpose |
|--------|--------------|-------------|---------|
| agent | `agent` | (library) | Core agent loop, tools, providers, MCP, sessions |
| blood-code | `blood-code` | `blood_code.main` | CLI app with TUI/plain renderers |
| perf | `perf` | `perf.main` | Heavy perf harness (50 tool turns) |
| perf/light | `perf_light` | `light.main` | Light startup probe (1 turn) |

## Key Files

- `workspace.blood` — defines members, toolchain version, grants
- `package.lock` — frozen deps (http, tls, walk, mcp, jsonrpc, etc.)
- `.github/workflows/ci.yml` — CI pipeline (check, lint, test, build, perf gate)
- `Makefile` — `build`, `test`, `lint`, `run` shortcuts
- `perf/measure.py` — Perf regression gate (wall time + RSS thresholds per OS)

## Build Commands (unchanged)

```bash
blood check --all-errors
blood lint
BLOOD_NO_VERDICT_CACHE=1 blood test       # 106 tests
blood build blood_code.main -o target/blood-code
blood build perf.main -o target/perf
blood build light.main -o target/perf_light
python3 -I perf/measure.py                # Perf gate
```

## Rationale

- **agent/** and **blood-code/** were already well-structured with subdirectories; no changes needed.
- **perf/** and **perf/light/** are correctly nested (workspace member inside member).
- **docs/** now holds all long-form docs; root is clean for newcomers.
- No code moved between members — only docs relocated and references updated.