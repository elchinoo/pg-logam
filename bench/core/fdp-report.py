#!/usr/bin/env python3
"""FDP-1 characterization report (HeapND-FDP track).

Reads bench/core/fdp-characterize.sh output (all.csv + split.csv) and prints a
per-workload write-composition table plus the P2/P3/P4 placement-policy
candidates grounded in measured shares.
"""
import csv
import sys
from collections import defaultdict


def load_rows(path, kind):
    out = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split("|")
            if parts[0] == "workload":
                continue
            if kind == "all" and len(parts) >= 10:
                out.append(parts)
            elif kind == "split" and len(parts) >= 10:
                out.append(parts)
    return out


def _i(x):
    return int(x) if x else 0


def main(all_path, split_path, outdir):
    allrows = load_rows(all_path, "all")
    split = defaultdict(lambda: defaultdict(int))
    for p in load_rows(split_path, "split"):
        w, phase, obj, backend, _context, writes, wbytes, ext, extb, fsyncs = p[:10]
        split[(w, phase, obj, backend)]["writes"] += _i(writes)
        split[(w, phase, obj, backend)]["write_bytes"] += _i(wbytes)
        split[(w, phase, obj, backend)]["extend_bytes"] += _i(extb)
        split[(w, phase, obj, backend)]["fsyncs"] += _i(fsyncs)

    lines = []
    hdr = (f"{'workload':<19}{'WAL_MB':>8}{'temp_MB':>8}{'rel_MB':>8}"
           f"{'chkpt%':>8}{'bgw%':>7}{'client%':>8}{'iowkr%':>7}{'sectors_MB':>11}"
           f"{'wal%':>6}{'temp%':>6}{'rel%':>6}")
    lines.append(hdr)
    for p in allrows:
        w, phase, wal, temp_b, *_rest, sectors = p
        if phase != "steady":
            continue
        wal = float(wal)
        tempb = float(temp_b) if temp_b else 0.0
        sect = int(sectors)
        rows = [(obj, b, d) for (ww, ph, obj, b), d in split.items()
                if ww == w and ph == "steady"]
        # pg_stat_io 'temp relation' tracks TEMP TABLES via the buffer
        # manager; executor tape temp files use pg_stat_database.temp_bytes,
        # which is the measure shown here.
        relb = sum(d["write_bytes"] + d["extend_bytes"]
                   for (obj, b, d) in rows if obj == "relation")
        walb = sum(d["write_bytes"] + d["extend_bytes"]
                   for (obj, b, d) in rows if obj == "wal")
        total_rel_writers = defaultdict(int)
        for (obj, b, d) in rows:
            if obj == "relation":
                total_rel_writers[b] += d["write_bytes"] + d["extend_bytes"]
        total = wal + tempb + relb or 1
        byw = {k: 100.0 * v / (relb or 1) for k, v in total_rel_writers.items()}
        lines.append(
            f"{w:<19}{wal/1048576:>8.1f}{tempb/1048576:>8.1f}{relb/1048576:>8.1f}"
            f"{byw.get('checkpointer', 0):>8.1f}{byw.get('background writer', 0):>7.1f}"
            f"{byw.get('client backend', 0):>8.1f}{byw.get('io worker', 0):>7.1f}"
            f"{sect*512/1048576:>11.1f}"
            f"{100*wal/total:>6.1f}{100*tempb/total:>6.1f}{100*relb/total:>6.1f}")
        _ = walb  # cross-check available in split.csv
    lines.append("")
    lines.append("policy candidates (measured shares >= 10% marked *):")
    for line in list(lines[1:]):
        if line.startswith("policy") or not line.strip():
            continue
        w = line[:19].strip()
        if not w or w == "workload":
            continue
        walp, tempp, relp = (float(x) for x in line.split()[-3:])
        cand = ["P2 WAL"]
        if tempp >= 10:
            cand.append("P3 temp*")
        if relp >= 10:
            cand.append("P4 relation*")
        lines.append(f"  {w}: " + ", ".join(cand))
    report = "\n".join(lines)
    with open(f"{outdir}/report.txt", "w") as f:
        f.write(report + "\n")
    print(report)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], sys.argv[3])
