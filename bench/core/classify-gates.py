#!/usr/bin/env python3
"""Summarize a matched-seed classifier run, including deferred writes."""
import argparse
import csv
import statistics
from collections import defaultdict

COLUMNS = (
    "workload treatment rep ops logical_bytes avg_row_bytes wal_steady "
    "writes_steady wb_bytes_steady sectors_steady wal_drain writes_drain "
    "sectors_drain ins upd del hot newpage dead_delta rel_bytes vm_av vm_af"
).split()


def summarize(path, reps):
    cells = defaultdict(dict)
    with open(path, newline="") as raw:
        for row in csv.DictReader(raw, fieldnames=COLUMNS, delimiter="|"):
            label = (row["workload"], row["treatment"])
            rep, ops, updates = (int(row[key]) for key in ("rep", "ops", "upd"))
            if rep in cells[label] or ops <= 0 or updates != ops:
                raise ValueError(f"Invalid replicate or update count: {label} rep {rep}")
            steady, drain = (int(row[key]) for key in ("sectors_steady", "sectors_drain"))
            cells[label][rep] = {
                "wal": sum(int(row[key]) for key in ("wal_steady", "wal_drain")) / ops,
                "steady_host": steady * 512 / ops if steady >= 0 else None,
                "host": (steady + drain) * 512 / ops if min(steady, drain) >= 0 else None,
                "hot_pct": 100 * int(row["hot"]) / updates,
                "size": int(row["rel_bytes"]) / 1048576,
            }
    if not cells:
        raise ValueError("No input rows")
    for label, runs in cells.items():
        if set(runs) != set(range(1, reps + 1)):
            raise ValueError(f"Missing replicates for {label}")
    return cells


def samples(cell, metric):
    values = [run[metric] for run in cell.values()]
    return values if all(value is not None for value in values) else []


def interval(cell, metric):
    values = samples(cell, metric)
    if not values:
        return "unavailable"
    return f"{statistics.median(values):.1f} [{min(values):.1f}, {max(values):.1f}]"


def capture(base, reference, learned, metric):
    groups = [samples(cell, metric) for cell in (base, reference, learned)]
    if not all(groups):
        return "unavailable"
    b, r, l = map(statistics.median, groups)
    if b <= 0 or (b - r) / b < 0.15:
        return "reference benefit <15%"
    noise = 3 * max(statistics.stdev(group) if len(group) > 1 else 0 for group in groups[:2])
    if b - r <= noise:
        return "reference benefit within 3 SD"
    return f"{(b - l) / (b - r):.2f}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("raw", help="headerless classifier all.csv")
    parser.add_argument("--reps", type=int, default=3)
    args = parser.parse_args()
    cells = summarize(args.raw, args.reps)
    print("Steady + drain unless noted. Median [min, max].")
    print("workload | treatment | WAL B/op | host B/op (steady) | host B/op | HOT % | main MiB")
    for (workload, treatment), runs in sorted(cells.items()):
        print(" | ".join([workload, treatment] + [
            interval(runs, metric) for metric in ("wal", "steady_host", "host", "hot_pct", "size")
        ]))
    print("\nCapture relative to heap:90, using steady + drain:")
    print("workload | hot fillfactor | WAL capture | host capture")
    for (workload, treatment), reference in sorted(cells.items()):
        if not treatment.startswith("refB-ff"):
            continue
        fillfactor = treatment.removeprefix("refB-ff")
        base = cells[(workload, "heap:90")]
        learned = cells[(workload, f"learned-ff{fillfactor}")]
        print(" | ".join((workload, fillfactor, *(
            capture(base, reference, learned, metric) for metric in ("wal", "host")
        ))))


if __name__ == "__main__":
    main()
