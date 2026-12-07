#!/usr/bin/env python3
"""perf-test summary: TPS + latency ratios, Gate D assertion."""
import statistics
import sys

raw, ops = sys.argv[1], int(sys.argv[2])
rows = [line.strip().split("|") for line in open(raw) if line.strip() and not line.startswith("#")]

def med(xs):
    return statistics.median(xs) if xs else float("nan")

tps = {}
lat = {"stock": {"p50": [], "p95": [], "p99": []}, "heapnd": {"p50": [], "p95": [], "p99": []}}
for r in rows:
    tag, kind = r[0], r[1]
    if kind == "lat":
        lat[tag]["p50"].append(float(r[3]))
        lat[tag]["p95"].append(float(r[4]))
        lat[tag]["p99"].append(float(r[5]))
    else:
        tps.setdefault((tag, kind), []).append(int(r[3]))

t = {k: ops * 1e9 / med(v) for k, v in tps.items()}
print(f"{'metric':<16}{'stock':>12}{'heapnd':>12}{'ratio':>8}{'verdict':>10}")
ok = True
for kind in ("upd", "ins", "sel"):
    sr, hr = t.get(("stock", kind)), t.get(("heapnd", kind))
    if sr and hr:
        ratio = hr / sr
        verdict = "PASS" if ratio >= 0.95 else "FAIL"
        ok = ok and ratio >= 0.95
        print(f"TPS {kind:<10}{sr:>12.0f}{hr:>12.0f}{ratio:>8.3f}{verdict:>10}")
for q in ("p50", "p95", "p99"):
    sr, hr = med(lat["stock"][q]), med(lat["heapnd"][q])
    ratio = hr / sr if sr else float("nan")
    verdict = "PASS" if ratio <= 1.10 else "FAIL"
    if q == "p99":
        ok = ok and ratio <= 1.10
    print(f"{q:<16}{sr:>12.0f}{hr:>12.0f}{ratio:>8.3f}{verdict:>10}")
sys.exit(0 if ok else 1)
