#!/bin/bash
# Secrets scan for blood-code CI
# Scans for ACTUAL secret values (not variable names) in tracked files

set -e

echo "Scanning for actual secret values..."

# Patterns that match actual secret VALUES (long random strings, base64, etc.)
# These are the patterns for real credentials, not field/variable names
SECRET_PATTERNS=(
    # AWS keys
    "AKIA[0-9A-Z]{16}"
    # GitHub tokens
    "gh[ps]_[0-9a-zA-Z]{36,}"
    # Generic API keys (32+ chars alphanumeric with dashes/underscores)
    "[a-zA-Z0-9_\-]{32,}"
    # Bearer tokens (long base64-like)
    "eyJ[a-zA-Z0-9_\-]+\.[a-zA-Z0-9_\-]+\.[a-zA-Z0-9_\-]+"
    # Private keys
    "-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----"
    # Slack tokens
    "xox[baprs]-[0-9a-zA-Z]{10,}"
)

FOUND=0

for pattern in "${SECRET_PATTERNS[@]}"; do
    if git grep -E "$pattern" -- ":!docs/**" ":!*.md" ":!LICENSE" ":!.gitignore" ":!.git/hooks/*" ":!package.lock" ":!.github/**" 2>/dev/null | grep -v "Binary file" | grep -v ".git/hooks/commit-msg"; then
        echo "  ^^^ Potential secret value pattern: $pattern"
        FOUND=1
    fi
done

# Check for credential files that shouldn't be tracked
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