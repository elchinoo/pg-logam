#!/usr/bin/env python3
"""Phase 3 classifier-comparison reporter (plan-04 section 10.4).

Reads the merged per-rep CSV produced by bench/core/classify.sh and prints:
  1. per (workload, treatment) medians of the steady-phase metrics,
  2. rep-to-rep spread (min..max) for noise assessment,
  3. benefit-capture ratios C = (W_H - W_L)/(W_H - W_R) per workload, with
     W_H the heap:90 tuned comparator (and heap:100 for reference), flagged
     NOT EVALUABLE where the reference benefit is within rep noise
     (|W_H - W_R| <= 3x pooled SD of the two baselines' reps).

Usage: bench/core/classify-report.py results/raw/classify-full/all.csv
"""
import csv
import statistics
import sys
from pathlib import Path
from collections import defaultdict

COLS = ("workload treatment rep ops logical_bytes avg_row_bytes wal_steady "
        "writes_steady wb_bytes_steady sectors_steady wal_drain writes_drain "
        "sectors_drain ins upd del hot newpage dead_delta rel_bytes vm_av vm_af").split()


def median(xs):
    return statistics.median(xs) if xs else float("nan")


def fmt(x, w=10, d=0):
    return f"{x:{w}.{d}f}" if x == x else f"{'-':>{w}}"


def main(path):
    rows = defaultdict(list)
    with open(path) as f:
        for r in csv.DictReader(f, fieldnames=COLS, delimiter="|"):
            rows[(r["workload"], r["treatment"])].append(r)

    # per-treatment medians
    agg = {}
    for (w, t), rs in sorted(rows.items()):
        ops = [float(r["ops"]) for r in rs]
        g = lambda k: [float(r[k]) for r in rs]
        agg[(w, t)] = dict(
            n=len(rs),
            wal_op=[w_ / o for w_, o in zip(g("wal_steady"), ops)],
            host_op=[s * 512 / o for s, o in zip(g("sectors_steady"), ops)],
            wr_op=[w_ / o for w_, o in zip(g("writes_steady"), ops)],
            hot_ratio=[h / u if u else 0.0 for h, u in zip(g("hot"), g("upd"))],
            newpage_op=[n_ / o for n_, o in zip(g("newpage"), ops)],
            rel_mb=[b / 1048576 for b in g("rel_bytes")],
            wal_drain_mb=[b / 1048576 for b in g("wal_drain")],
            host_drain_mb=[s * 512 / 1048576 for s in g("sectors_drain")],
        )

    print("== medians per workload x treatment (steady phase) ==")
    hdr = (f"{'workload':<19}{'treatment':<14}{'reps':>4}{'WAL_B/op':>10}"
           f"{'host_B/op':>11}{'writes/op':>10}{'hot_ratio':>10}{'newpg/op':>9}"
           f"{'rel_MB':>9}{'drainWAL_MB':>12}{'drainHost_MB':>13}")
    print(hdr)
    for (w, t), a in agg.items():
        print(f"{w:<19}{t:<14}{a['n']:>4}"
              f"{fmt(median(a['wal_op']))}{fmt(median(a['host_op']), 11)}"
              f"{fmt(median(a['wr_op']))}{fmt(median(a['hot_ratio']), 10, 2)}"
              f"{fmt(median(a['newpage_op']), 9, 2)}{fmt(median(a['rel_mb']), 9, 1)}"
              f"{fmt(median(a['wal_drain_mb']), 12, 1)}{fmt(median(a['host_drain_mb']), 13, 1)}")
        for k in ("wal_op", "host_op"):
            xs = a[k]
            if len(xs) > 1:
                print(f"{'':<33} {k}: min {min(xs):.0f} max {max(xs):.0f}"
                      f" sd {statistics.stdev(xs):.0f}")

    print("\n== benefit capture C = (W_H - W_L)/(W_H - W_R) ==")
    print("(NOT EVALUABLE when |W_H - W_R| <= 3 * pooled baseline SD;")
    print(" refB/learned paired by equal hot fillfactor)")
    print(f"{'workload':<19}{'metric':<10}{'base':<9}{'C':>7}  note")
    for w in sorted({w for w, _ in agg}):
        for metric in ("wal_op", "host_op"):
            for base in ("heap:90", "heap:100"):
                if (w, base) not in agg:
                    continue
                wh = agg[(w, base)][metric]
                wh_m = median(wh)
                ffs = sorted({t.split("-ff")[1] for (ww, t) in agg
                              if ww == w and t.startswith("refB-ff")})
                for ff in ffs:
                    rb, ln = agg.get((w, f"refB-ff{ff}")), agg.get((w, f"learned-ff{ff}"))
                    if not rb or not ln:
                        continue
                    wr_m, wl_m = median(rb[metric]), median(ln[metric])
                    pooled = 0.0
                    if len(wh) > 1:
                        pooled = statistics.stdev(wh)
                    if len(rb[metric]) > 1:
                        pooled = max(pooled, statistics.stdev(rb[metric]))
                    denom = wh_m - wr_m
                    if abs(denom) <= 3 * pooled:
                        note, c = f"NOT EVALUABLE (benefit {denom:.0f} <= 3*SD {3*pooled:.0f})", None
                    else:
                        note, c = f"ff{ff}", (wh_m - wl_m) / denom
                    print(f"{w:<19}{metric:<10}{base:<9}"
                          f"{fmt(c, 7, 2) if c is not None else '      -'}  {note}")
    print("\n== random control vs reference (same row budget, ff75) ==")
    for w in sorted({w for w, _ in agg}):
        rb, rc = agg.get((w, "refB-ff75")), agg.get((w, "refC-ff75"))
        if rb and rc:
            print(f"{w}: refB host_B/op {median(rb['host_op']):.0f} vs "
                  f"refC {median(rc['host_op']):.0f}; "
                  f"WAL {median(rb['wal_op']):.0f} vs {median(rc['wal_op']):.0f}; "
                  f"hot_ratio {median(rb['hot_ratio']):.2f} vs {median(rc['hot_ratio']):.2f}")


if __name__ == "__main__":
    default = Path(__file__).resolve().parents[2] / "results/raw/classify-full/all.csv"
    main(sys.argv[1] if len(sys.argv) > 1 else default)
