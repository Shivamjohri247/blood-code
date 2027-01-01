#!/bin/bash
set -e

echo "Scanning for actual secret values..."

SECRET_PATTERNS=(
    "AKIA[0-9A-Z]{16}"
    "gh[ps]_[0-9a-zA-Z]{36,}"
    "sk-[a-zA-Z0-9\-_]{20,}"
    "nvapi-[a-zA-Z0-9\-_]{20,}"
    "eyJ[a-zA-Z0-9_\-]+\.[a-zA-Z0-9_\-]+\.[a-zA-Z0-9_\-]+"
    "-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----"
    "xox[baprs]-[0-9a-zA-Z]{10,}"
)

FOUND=0

for pattern in "${SECRET_PATTERNS[@]}"; do
    matches=$(git grep -nE "$pattern" -- ":!docs/**" ":!*.md" ":!LICENSE" ":!.gitignore" ":!.git/hooks/*" ":!package.lock" ":!.github/**" 2>/dev/null | grep -v "Binary file" | grep -v ".git/hooks/commit-msg" || true)
    if [ -n "$matches" ]; then
        echo "  Potential secret value pattern: $pattern"
        echo "$matches" | cut -d: -f1-2 | sed 's/^/  /'
        FOUND=1
    fi
done

CRED_FILES=(
    ".env"
    "kilo.jsonc"
    "nvidia_api_key"
)

for cred_file in "${CRED_FILES[@]}"; do
    if git ls-files | grep -E "(^|/)${cred_file}$" 2>/dev/null; then
        echo "ERROR: Credential file tracked in git: $cred_file"
        FOUND=1
    fi
done

if [ $FOUND -eq 1 ]; then
    echo "ERROR: Potential secrets/credentials detected in repository"
    exit 1
fi

echo "No actual secret values detected."
exit 0