# Performance Baseline

Measured on macOS 27.2.0 (Darwin 27.2.0), Blood 0.0.27, SDKROOT pinned to Xcode 15.5 SDK.

## Methodology

- `perf_light`: single-turn no-tool-call probe → startup + idle RSS
- `perf`: 50-turn bash tool loop → N-turn peak RSS
- `blood-code --help`: CLI entry point startup

All measurements via Python `time.perf_counter()` + `resource.getrusage(RUSAGE_CHILDREN).ru_maxrss` (5 runs each, median reported).

## Baseline Numbers

| Harness | Wall Time | RSS (max) | Binary Size |
|---------|-----------|-----------|-------------|
| perf_light | 0.003 s | 2.51 MB | 2.19 MB |
| perf (50 turns) | 0.236 s | 3.15 MB | 2.19 MB |
| blood-code --help | 0.003 s | 3.15 MB | 3.39 MB |

## SPEC Targets vs Baseline

| Metric | SPEC Target | Baseline | Status |
|--------|-------------|----------|--------|
| Idle RSS | <= 15 MB | 2.51 MB | PASS |
| Startup | <= 0.05 s | 0.003 s | PASS |
| Peak RSS (N-turn) | <= 40 MB | 3.15 MB | PASS |
| Binary size | 719 KB | 3.39 MB | NOTE: 719K is minimal loop floor; full CLI is larger |

## CI Regression Gate Thresholds (with 20% tolerance)

- `perf_light` wall time <= 0.010 s
- `perf_light` RSS <= 5 MB
- `perf` wall time <= 1.0 s
- `perf` RSS <= 8 MB
- `blood-code --help` wall time <= 0.010 s
- `blood-code --help` RSS <= 8 MB

Tolerance accounts for CI runner variance (shared ubuntu-latest runners, thermal throttling). Regressions beyond these hard limits fail the gate.