# fdp-00 — FDP-0 environment qualification (HeapND-FDP track)

Date: 2026-12-01. Host: the research machine. Verdict: **device experiments
blocked on hardware; file-level characterization (FDP-1) proceeds now.**

## Kernel

- `uname -r`: **7.0.0-44-generic** — >= 6.16, so the block-layer
  write-stream plumbing (bio stream association, `io_uring_sqe.write_stream`)
  is present in principle.  The characterization paper used a patched 6.9;
  our kernel is newer than the merged-support baseline.

## Devices (nvme CLI not installed; sysfs used)

| Device | Model | Size | Role | max_write_streams |
|---|---|---|---|---|
| /dev/nvme0n1 | WD Blue SN570 (fw 234100WD) | 931.5G | system + DB test dirs (via LVM) | **0** |
| /dev/nvme1n1 | SM2P41D8Q-512GC1 (ADATA/Silicon Motion) | 476.9G | second system drive | **0** |

Both devices are consumer-grade.  `max_write_streams=0` on both, so even the
Linux write-stream path has nothing to map to.  FDP (multiple Reclaim Unit
Handles, directive placement) is a datacenter feature (e.g. Samsung
PM9D3a-class devices) and is **not available on this machine**.  `nvme` CLI
is absent and sudo is unusable, so FDP log-page queries (configs/status/
stats, HBMW/MBMW) cannot be run here either; nvme can be built from source
without root when FDP hardware arrives.

## Filesystems under the DB test paths

- /tmp: ext4 on LVM (nvme0n1p4) — where harness clusters live.
- /proj: btrfs on LVM (nvme0n1p4) — where the repo and research trees live.

Buffered PostgreSQL traffic therefore lands on a single consumer device
through two different filesystems — worth remembering when comparing
cross-filesystem results.

## Consequences for the track

1. **FDP-0 hardware gate: FAIL (expected)** — no FDP-capable device.
   Device-WAF claims are impossible here; we must not manufacture them.
2. **FDP-1 proceeds**: PostgreSQL's own write composition (WAL vs relation
   vs temp files, who writes what) needs no special hardware and decides
   the P2/P3/P4 policy table.
3. **QEMU FDP emulation** (CacheLib-documented approach) remains an option
   to validate the *software propagation path* only — it does not emulate
   NAND garbage collection, so it cannot validate WAF improvements.
   Deferred until FDP-2 is implemented and a testbed is justified.
4. When an FDP-capable device + nvme CLI become available, the
   qualification protocol in the proposal (hint -> stream -> placement
   identifier -> device statistics chain) is already written in
   tmp/plan-04-fdp.md's FDP-0 section and can be executed directly.

## nvme-from-source note (for later)

`nvme` userspace builds with make only and can be installed under
/proj/pgsql/install/nvme without root; needed for `nvme fdp configs/
status/stats` when hardware arrives.
