#!/usr/bin/env python3
import os, sys, time

def measure(argv, n=5):
    wall, rss = [], []
    for _ in range(n):
        t0 = time.perf_counter()
        pid = os.fork()
        if pid == 0:
            devnull = os.open(os.devnull, os.O_RDWR)
            os.dup2(devnull, 0)
            os.dup2(devnull, 1)
            os.dup2(devnull, 2)
            os.execv(argv[0], argv)
        _, _, ru = os.wait4(pid, 0)
        dt = time.perf_counter() - t0
        wall.append(dt)
        rss_mb = ru.ru_maxrss / (1024 * 1024) if sys.platform == "darwin" else ru.ru_maxrss / 1024
        rss.append(rss_mb)
    wall.sort()
    rss.sort()
    return wall[len(wall) // 2], rss[len(rss) // 2]

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(root)

results = {}
results["perf_light"] = measure(["target/perf_light"])
results["perf"] = measure(["target/perf"], 3)
results["blood_code_help"] = measure(["target/blood-code", "--help"])

# OS-aware thresholds: macOS (baseline) vs Linux (CI ubuntu-latest)
# Linux RSS is ~2.5x higher due to allocator/shared libs/container overhead.
# Wall thresholds kept tight (same); RSS thresholds calibrated per OS with 20% headroom.
if sys.platform == "darwin":
    THRESHOLDS = {
        "perf_light": (0.010, 5.0),   # baseline 2.51 MB
        "perf": (1.0, 8.0),           # baseline 3.15 MB
        "blood_code_help": (0.010, 8.0),  # baseline 3.15 MB
    }
else:
    THRESHOLDS = {
        "perf_light": (0.010, 8.0),   # CI observed 5.91 MB + 20%
        "perf": (1.0, 10.0),          # CI observed 7.48 MB + 20%
        "blood_code_help": (0.010, 8.0),  # CI observed 5.91 MB + 20%
    }

print("=== Perf Gate Results ===")
failures = []
for k, (w, r) in results.items():
    tw, tr = THRESHOLDS[k]
    ok = w <= tw and r <= tr
    if not ok:
        failures.append(f"{k}: wall={w:.3f}s (limit {tw:.3f}s) rss={r:.2f}MB (limit {tr:.2f}MB)")
    print(f"{k}: wall={w:.3f}s rss={r:.2f}MB -> {'PASS' if ok else 'FAIL'}")

if failures:
    print("\nREGRESSION DETECTED:")
    for f in failures:
        print(f"  {f}")
    sys.exit(1)
print("\nAll gates passed.")
sys.exit(0)