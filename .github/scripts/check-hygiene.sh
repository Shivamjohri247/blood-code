#!/bin/bash
set -e

FOUND=0

for path in ".harness" "docs/superpowers/plans" "docs/superpowers/specs" "docs/LESSONS.md" "docs/harness"; do
    if git ls-files | grep -E "^${path}(/|$)" 2>/dev/null; then
        echo "ERROR: Forbidden tracked path found: $path"
        FOUND=1
    fi
done

ALLOWED_ROOT_DIRS="agent blood-code perf docs .github"
for dir in $(git ls-files | sed -E 's|^([^/]+)/.*|\1|' | sort -u); do
    if echo "$ALLOWED_ROOT_DIRS" | grep -qw "$dir"; then
        continue
    fi
    if git ls-files | grep -Eq "^${dir}/"; then
        echo "ERROR: Forbidden tracked root directory: $dir"
        FOUND=1
    fi
done

if [ $FOUND -eq 1 ]; then
    exit 1
fi

exit 0