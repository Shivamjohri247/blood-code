#!/bin/bash
# Secrets scan for blood-code CI
# Scans for ACTUAL secret values (not variable names) in tracked files

set -e

echo "Scanning for actual secret values..."

# Patterns that match actual secret VALUES (long random strings, base64, etc.)
# These are the patterns for real credentials, not field/variable names
# Generic 32+ alnum pattern removed 2027-01-01: false-positives on long test
# names (theme_*_tests.blood); vendor prefixes below cover real key formats.
SECRET_PATTERNS=(
    # AWS keys
    "AKIA[0-9A-Z]{16}"
    # GitHub tokens
    "gh[ps]_[0-9a-zA-Z]{36,}"
    # Vendor API keys (OpenAI/Anthropic sk-, NVIDIA nvapi-)
    "sk-[a-zA-Z0-9\-_]{20,}"
    "nvapi-[a-zA-Z0-9\-_]{20,}"
    # Bearer tokens (long base64-like, JWT format)
    "eyJ[a-zA-Z0-9_\-]+\.[a-zA-Z0-9_\-]+\.[a-zA-Z0-9_\-]+"
    # Private keys
    "-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----"
    # Slack tokens
    "xox[baprs]-[0-9a-zA-Z]{10,}"
)

FOUND=0

for pattern in "${SECRET_PATTERNS[@]}"; do
    # Capture matches without printing the matched line content (which could
    # leak the secret value into CI logs). Report only file:line metadata +
    # pattern name.
    matches=$(git grep -nE "$pattern" -- ":!docs/**" ":!*.md" ":!LICENSE" ":!.gitignore" ":!.git/hooks/*" ":!package.lock" ":!.github/**" 2>/dev/null | grep -v "Binary file" | grep -v ".git/hooks/commit-msg" || true)
    if [ -n "$matches" ]; then
        echo "  Potential secret value pattern: $pattern"
        echo "$matches" | cut -d: -f1-2 | sed 's/^/  /'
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