#!/usr/bin/env python3
"""Offline hot-key prediction on an ordered, committed update trace."""
import argparse
from collections import Counter, defaultdict
import csv
import hashlib
import json
from pathlib import Path
import random
import statistics


def read_trace(path):
    with path.open(newline="") as stream:
        rows = csv.DictReader(stream)
        if rows.fieldnames != ["op", "key"]:
            raise ValueError("Trace header must be op,key")
        previous = -1
        keys = []
        for row in rows:
            op = int(row["op"])
            if op <= previous or not row["key"]:
                raise ValueError("Trace sequence must strictly increase and keys must be nonempty")
            previous = op
            keys.append(row["key"])
        return keys


def generate_demo(window, seed):
    rng = random.Random(seed)
    for i in range(30):
        base = 20 * (i // 5)
        for _ in range(window):
            yield str(base + rng.randrange(20) if rng.random() < 0.8 else rng.randrange(1000))


def feature(recent, older):
    # Discrete log-frequency bins and a recency trend. Fit only on prior windows.
    return recent.bit_length(), older.bit_length()


def score(trace, window, budget, train_fraction):
    counts = [Counter(trace[i : i + window]) for i in range(0, len(trace) - window + 1, window)]
    split = int(len(counts) * train_fraction)
    if not 3 <= split < len(counts):
        raise ValueError("Need at least two history windows, one training target and one test target")

    candidates, hits = defaultdict(int), defaultdict(int)
    for i in range(2, split):
        a, b, future = counts[i - 1], counts[i - 2], counts[i]
        for key in a.keys() | b.keys():
            state = feature(a[key], b[key])
            candidates[state] += 1
            hits[state] += key in future

    records = []
    for i in range(split, len(counts)):
        a, b, future = counts[i - 1], counts[i - 2], counts[i]
        keys = a.keys() | b.keys()
        k = min(budget, len(keys))

        def model(key):
            state = feature(a[key], b[key])
            return (hits[state] + 1) / (candidates[state] + 2)

        rankings = {
            "last_window": lambda key: a[key],
            "decayed_count": lambda key: 2 * a[key] + b[key],
            "learned_recurrence": model,
        }
        for name, scorer in rankings.items():
            chosen = sorted(keys, key=lambda key: (-scorer(key), -a[key], key))[:k]
            matched = sum(key in future for key in chosen)
            records.append({
                "target_window": i, "policy": name, "budget": budget, "selected": k,
                "future_distinct": len(future), "matched_keys": matched,
                "precision": matched / k if k else 0.0,
                "recall": matched / len(future),
                "covered_updates": sum(future[key] for key in chosen) / sum(future.values()),
            })
    return split, records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("trace", nargs="?", type=Path, help="CSV with op,key columns")
    source.add_argument("--demo", action="store_true", help="generate a synthetic moving-hotspot trace")
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--window", type=int, default=500)
    parser.add_argument("--budget", type=int, default=20)
    parser.add_argument("--train-fraction", type=float, default=0.6)
    parser.add_argument("--seed", type=int, default=19)
    args = parser.parse_args()
    if args.window <= 0 or args.budget <= 0 or not 0 < args.train_fraction < 1:
        parser.error("Window and budget must be positive with train fraction between 0 and 1")
    args.out.mkdir(parents=True, exist_ok=True)
    if args.demo:
        trace = list(generate_demo(args.window, args.seed))
        path = args.out / "synthetic-trace.csv"
        with path.open("x", newline="") as stream:
            writer = csv.writer(stream)
            writer.writerow(("op", "key"))
            writer.writerows(enumerate(trace, start=1))
    else:
        path = args.trace
        trace = read_trace(path)
    split, records = score(trace, args.window, args.budget, args.train_fraction)
    with (args.out / "heat-windows.csv").open("x", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=records[0])
        writer.writeheader()
        writer.writerows(records)
    summary = {
        "source": "synthetic" if args.demo else "supplied committed trace",
        "trace_sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
        "seed": args.seed if args.demo else None,
        "updates": len(trace), "window": args.window, "key_budget": args.budget,
        "first_test_window": split,
        "partial_tail_excluded": len(trace) % args.window,
        "averages_by_policy": {
            policy: {
                metric: statistics.mean(row[metric] for row in records if row["policy"] == policy)
                for metric in ("precision", "recall", "covered_updates")
            }
            for policy in sorted({row["policy"] for row in records})
        },
    }
    data = json.dumps(summary, indent=2) + "\n"
    with (args.out / "heat-summary.json").open("x") as stream:
        stream.write(data)
    print(data, end="")


if __name__ == "__main__":
    main()
