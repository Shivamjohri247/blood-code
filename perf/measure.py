#!/usr/bin/env python3
import subprocess, resource, time, sys, os, json

def run(argv, n=5):
    times = []
    rsses = []
    for _ in range(n):
        t0 = time.perf_counter()
        p = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        dt = time.perf_counter() - t0
        rss = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1e6  # MB
        times.append(dt)
        rsses.append(rss)
    times.sort()
    rsses.sort()
    return times[len(times)//2], rsses[len(rsses)//2]

os.chdir('/Users/shivamjohri/workspace/code/open-source/new-work/blood-code-wt/perf')

results = {}
results['perf_light'] = {}
results['perf_light']['wall'], results['perf_light']['rss'] = run(['target/perf_light'])
results['perf'] = {}
results['perf']['wall'], results['perf']['rss'] = run(['target/perf'], 3)
results['blood_code_help'] = {}
results['blood_code_help']['wall'], results['blood_code_help']['rss'] = run(['target/blood-code', '--help'])

# Thresholds (from BASELINE.md with 20% tolerance)
THRESHOLDS = {
    'perf_light': {'wall': 0.010, 'rss': 5.0},
    'perf': {'wall': 1.0, 'rss': 8.0},
    'blood_code_help': {'wall': 0.010, 'rss': 8.0},
}

print("=== Perf Gate Results ===")
failures = []
for k, v in results.items():
    t = THRESHOLDS[k]
    wall_ok = v['wall'] <= t['wall']
    rss_ok = v['rss'] <= t['rss']
    status = "PASS" if (wall_ok and rss_ok) else "FAIL"
    if not (wall_ok and rss_ok):
        failures.append(f"{k}: wall={v['wall']:.3f}s (limit {t['wall']:.3f}s) rss={v['rss']:.2f}MB (limit {t['rss']:.2f}MB)")
    print(f"{k}: wall={v['wall']:.3f}s rss={v['rss']:.2f}MB -> {status}")

if failures:
    print("\nREGRESSION DETECTED:")
    for f in failures:
        print(f"  {f}")
    sys.exit(1)
else:
    print("\nAll gates passed.")
    sys.exit(0)