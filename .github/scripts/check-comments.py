#!/usr/bin/env python3
import os, subprocess, sys

def check_blood_comments():
    result = subprocess.run(
        ["grep", "-rnE", r"^\s*(//|#)", "--include=*.blood", "."],
        capture_output=True, text=True
    )
    if result.stdout.strip():
        print("ERROR: Comments found in .blood files")
        print(result.stdout)
        return False
    return True

def check_other_comments():
    extensions = [".sh", ".py", ".yml", ".yaml", "Makefile"]
    skip_files = {"check-comments.py", "check-hygiene.py"}
    violations = []

    for root, dirs, files in os.walk("."):
        dirs[:] = [d for d in dirs if d not in [".git", "target"]]
        for file in files:
            filepath = os.path.join(root, file)
            if file in skip_files:
                continue
            if any(filepath.endswith(ext) for ext in extensions):
                with open(filepath, "r") as f:
                    for i, line in enumerate(f, 1):
                        if i == 1 and line.startswith("#!"):
                            continue
                        if "#" in line:
                            violations.append(f"{filepath}:{i}:{line.rstrip()}")

    if violations:
        print("ERROR: Comments found in .sh/.py/.yml/.yaml/Makefile files (shebang on line 1 allowed)")
        for v in violations:
            print(v)
        return False
    return True

if __name__ == "__main__":
    print("Checking for comments in code files...")
    ok = True
    ok = check_blood_comments() and ok
    ok = check_other_comments() and ok
    sys.exit(0 if ok else 1)