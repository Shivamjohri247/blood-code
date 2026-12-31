# Contributing to blood-code

Build with the pinned Blood 0.0.27 toolchain (see the SDKROOT pin at the top of docs/PLAN.md):

    make build   # blood build blood_code.main -o target/blood-code
    make test    # blood test
    make lint    # blood check && blood lint
    make run     # ./target/blood-code

Commit messages use conventional-commit style (`feat:`, `fix:`, `chore:`, ...).
No AI-attribution trailer of any kind (no attribution trailer, no generated-by line).

Product spec: `docs/SPEC.md`. Implementation plan: `docs/PLAN.md`.
