#!/usr/bin/env python3
"""diff-test comparison: fingerprints equal + verify_heap clean."""
import sys

rows = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    tag, w, fp, cnt, vh = line.split("|")
    rows[w] = rows.get(w, {})
    rows[w][tag] = (fp, cnt, vh)

ok = True
print(f"{'workload':<18}{'fp-equal':>9}{'count-eq':>9}{'verify_heap':>12}")
for w, builds in rows.items():
    stock = builds.get("stock")
    heapnd = builds.get("heapnd")
    if not stock or not heapnd:
        ok = False
        print(f"{w:<18}{'missing':>9}")
        continue
    fp_eq = "PASS" if stock[0] == heapnd[0] else "FAIL"
    cnt_eq = "PASS" if stock[1] == heapnd[1] else "FAIL"
    vh = "PASS" if heapnd[2] == "t" else ("SKIP" if heapnd[2] == "skip" else "FAIL")
    if fp_eq != "PASS":
        ok = False
    if cnt_eq != "PASS":
        ok = False
    if vh == "FAIL":
        ok = False
    print(f"{w:<18}{fp_eq:>9}{cnt_eq:>9}{vh:>12}")
sys.exit(0 if ok else 1)
