#!/usr/bin/env python3
"""Run HeapND research tasks and retain a verifiable record of each run."""

import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import uuid

ROOT = Path(__file__).resolve().parents[1]
CORE_CHECKS = tuple(
    ("sh", f"test/core/{name}-test.sh")
    for name in ("stamp", "coord", "bulk", "dir", "fdp", "isolation", "crash", "truncate-guard")
) + (("sh", "test/core/bounds-report.sh"),)
LEGACY = ("baseline", "bulk", "churn", "churn_diag", "counter", "hintbits", "hotrow",
          "insert_scale", "io", "ttl")
TASKS = {
    "build-stock": (("tools/build-postgres.sh", "stock"),),
    "build-heapnd": (("tools/build-postgres.sh", "heapnd"),),
    "verify-source": (("tools/verify-postgres.sh",),),
    "test-postgres": (("make", "-C", "build/postgres/heapnd/src/test/regress", "check"),),
    "test-extension": (("sh", "tools/test-extension.sh"),),
    "test-core": CORE_CHECKS,
    "qualify": (("sh", "test/qualify.sh"),),
    "differential": (("sh", "test/core/diff-test.sh"),),
    "classifier": (("sh", "bench/core/classify.sh"),),
    "adaptive": (("sh", "bench/core/adapt-measure.sh"),),
    "workload": (("sh", "bench/core/workload.sh"),),
    "performance": (("sh", "bench/core/perf-test.sh"),),
    "maintenance": (("sh", "bench/core/maint-measure.sh"),),
    "expiry": (("sh", "bench/core/ttl-measure.sh"),),
    "heat": (("sh", "bench/core/heat-measure.sh"),),
    "fdp": (("sh", "bench/core/fdp-characterize.sh"),),
    "device": (("sh", "bench/device/device.sh"),),
    "trace-export": (("sh", "tools/export-study-trace.sh"),),
    "trace": ((sys.executable, "tools/trace_heat.py"),),
    **{f"legacy-{name}": (("sh", f"bench/legacy/{name}.sh"),) for name in LEGACY},
}
# Record only declared research parameters. Credentials and the full shell environment stay out.
PARAMETERS = frozenset(
    "JOBS PG_CONFIG PG_CONFIGS STOCK_CONFIG HEAPND_CONFIG STOCK_BIN HEAPND_BIN "
    "ROWS REPS OPS LATOPS TRACE_REP STEADY_OPS PAYLOAD TREATMENTS SWEEP BASELINES WL WORKLOAD_DIR "
    "SHARED_BUFFERS AUTOVACUUM PARITY_WINDOW BURN_WINDOW DEVICE_DIR HEAPND_BENCH_UNSAFE "
    "TTL_ROWS TTL_CYCLES BUCKETS HEAPND HEAPND_STAMP HEAPND_HOT HEAPND_HOT_FF "
    "HEAPND_COLD_FF HEAPND_BATCH HEAPND_STAMP_HOT HEAPND_DECAY HEAPND_DECAY_WINDOW"
    .split()
)


def utc_now():
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


def checksum(path):
    with path.open("rb") as source:
        digest = hashlib.sha256()
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def git(*parts):
    return subprocess.check_output(["git", *parts], cwd=ROOT, text=True).strip()


def source_inputs():
    paths = [ROOT / "Makefile", ROOT / "extension/Makefile", ROOT / "postgres/patches/history/series"]
    for directory in ("bench", "test", "tools", "extension", "postgres/patches"):
        paths.extend(
            path for path in (ROOT / directory).rglob("*")
            if path.is_file() and path.suffix in {".py", ".sh", ".sql", ".c", ".h", ".patch", ".control"}
            and "results" not in path.parts
        )
    # The consolidated patch describes the import. Hash the live files it names too.
    patch = (ROOT / "postgres/patches/against-19.0.patch").read_text()
    paths.extend(ROOT / "postgres/source" / name for name in re.findall(r"^\+\+\+ b/(.+)$", patch, re.M))
    binaries = [ROOT / f"build/install/{variant}/bin/postgres" for variant in ("stock", "heapnd")]
    return {
        str(path.relative_to(ROOT)): checksum(path) for path in sorted(set(paths + binaries))
        if path.is_file()
    }


def save(path, manifest):
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    temp.replace(path)


def run(args):
    settings = {name: os.environ[name] for name in PARAMETERS if name in os.environ}
    for setting in args.setting:
        name, sep, value = setting.partition("=")
        if not sep or name not in PARAMETERS:
            raise ValueError(f"Unknown experiment setting: {name}")
        settings[name] = value
    for name in ("PG_CONFIG", "DEVICE_DIR", "WORKLOAD_DIR"):
        if name in settings and (name != "PG_CONFIG" or "/" in settings[name]):
            settings[name] = str(Path(settings[name]).resolve())
    if args.extra and len(TASKS[args.task]) != 1:
        raise ValueError("Extra arguments require a single-command task")
    if args.task.startswith("legacy-") and settings.get("HEAPND_BENCH_UNSAFE") != "1":
        raise ValueError("Legacy benchmarks need an explicitly configured scratch server and HEAPND_BENCH_UNSAFE=1")
    if args.task == "device" and not (
        settings.get("DEVICE_DIR") and settings.get("HEAPND_BENCH_UNSAFE") == "1"
    ):
        raise ValueError("Device runs require DEVICE_DIR and HEAPND_BENCH_UNSAFE=1")

    base = args.runs.resolve()
    base.mkdir(parents=True, exist_ok=True)
    stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%S")
    directory = base / f"{stamp}-{args.task}-{uuid.uuid4().hex[:8]}"
    directory.mkdir()
    artifacts = directory / "artifacts"
    artifacts.mkdir()
    env = os.environ.copy()
    env.update(settings)
    # Drivers use different names for archived raw output. Both point inside this run.
    env.update(OUT=str(artifacts), RAW=str(artifacts / "workload.csv"))
    env.pop("HC_DIR", None)
    env.setdefault("PG_CONFIGS", str(ROOT / "build/install/heapnd/bin/pg_config"))
    commands = [list(command) + args.extra for command in TASKS[args.task]]
    if args.task == "qualify" and not args.extra:
        commands[0] += "replication pitr upgrade crash prepared cancel segments manybackend ssi".split()
    if args.task == "trace":
        commands[0] += ["--out", str(artifacts)]
    if args.task == "classifier":
        commands.append([
            sys.executable, "bench/core/classify-gates.py", str(artifacts / "all.csv"),
            "--reps", settings.get("REPS", "3")
        ])
    manifest = {
        "schema": 1, "task": args.task, "started_utc": utc_now(), "status": "running",
        "git_head": git("rev-parse", "HEAD"),
        "git_dirty": bool(git("status", "--porcelain")), "platform": platform.platform(),
        "cpu_count": os.cpu_count(),
        "settings": {name: env[name] for name in PARAMETERS if name in env},
        "commands": commands, "inputs_sha256": source_inputs(),
        "steps": [], "artifacts_sha256": {},
    }
    if args.task == "trace":
        for argument in args.extra:
            trace = ROOT / argument
            if trace.is_file():
                manifest["trace_sha256"] = checksum(trace)
                break
    manifest_path = directory / "manifest.json"
    save(manifest_path, manifest)
    print(directory, flush=True)
    rc = 0
    try:
        for i, command in enumerate(commands, 1):
            log = directory / f"{i:02}.log"
            with log.open("w") as output:
                result = subprocess.run(command, cwd=ROOT, env=env, stdout=output, stderr=subprocess.STDOUT)
            rc = result.returncode
            manifest["steps"].append({"log": log.name, "exit_code": rc})
            save(manifest_path, manifest)
            if rc:
                print(f"{args.task} failed. See {log}", file=sys.stderr)
                break
        manifest["status"] = "pass" if rc == 0 else "fail"
    except BaseException:
        manifest["status"] = "interrupted"
        raise
    finally:
        manifest["ended_utc"] = utc_now()
        manifest["artifacts_sha256"] = {
            str(path.relative_to(directory)): checksum(path) for path in sorted(directory.rglob("*"))
            if path.is_file() and path != manifest_path
        }
        save(manifest_path, manifest)
    return rc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("list")
    runner = actions.add_parser("run")
    runner.add_argument("task", choices=TASKS)
    runner.add_argument("--runs", type=Path, default=ROOT / "build/research")
    runner.add_argument("--set", dest="setting", action="append", default=[])
    runner.add_argument("--arg", dest="extra", action="append", default=[])
    verifier = actions.add_parser("verify")
    verifier.add_argument("directory", type=Path)
    args = parser.parse_args()
    if args.action == "list":
        print("\n".join(TASKS))
        return 0
    if args.action == "verify":
        directory = args.directory.resolve()
        manifest = json.loads((directory / "manifest.json").read_text())
        for name, expected in manifest["artifacts_sha256"].items():
            if checksum(directory / name) != expected:
                raise ValueError(f"Checksum mismatch: {name}")
        print(f"{manifest['task']}: {manifest['status']}. Artifact checksums match.")
        return 0
    (ROOT / "build").mkdir(exist_ok=True)
    with (ROOT / "build/research.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return run(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
