# Linux integration

The imported FDP work implements PostgreSQL-side file lifetime hints. Its implementation lives in [PostgreSQL write_placement.c](../../postgres/source/src/backend/storage/file/write_placement.c) and the associated [FDP patch](../../postgres/patches/history/heapnd-fdp.patch).

[Kernel work](kernel/) and [eBPF observation code](ebpf/) have separate locations. The supplied research trees contained no Linux kernel patches or eBPF program sources. The [FDP plan](../../plan/plan-04-fdp.md) describes what must be observed at filesystem, block and NVMe layers before inferring placement. [Environment qualification](../../results/reports/fdp-00.md) documents the machine and device limitations behind the existing experiments.
