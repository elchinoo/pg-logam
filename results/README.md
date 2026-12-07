# Research evidence

[Consolidation validation](reports/reconciliation.md) records the checks run after the tree move. The [corrected classifier, performance and trace study](reports/classifier-corrected.md) contains the latest measurements and their gate verdicts.

[Reports](reports/) includes the historical assessment, NAND host-write experiment, Phase 0B benchmark report, feasibility reports 01–11 and the first three FDP reports. Start with the [Phase 6 qualification report](reports/feas-08.md), [maintenance](reports/feas-09.md), [expiry](reports/feas-10.md) and [adaptive decay](reports/feas-11.md).

[Raw evidence](raw/) preserves the classifier files originally stored under `plan/` and recoverable run logs and CSVs from `/tmp`. These are historical files. Local output paths and notices inside them are part of the record. Some temporary outputs cited by the reports were no longer on disk. Database directories, generated binaries and build logs are outside the research data set.

| Data | Provenance and scope |
|---|---|
| [legacy](raw/legacy/), [early-core](raw/early-core/) | Historical write/TTL summaries and early regression transcripts, including unsuccessful research runs |
| [classify-full](raw/classify-full/) | Phase 3 classifier matrix, with [driver transcript](raw/classify-full.log) |
| [diff-full](raw/diff-full/), [diff-test](raw/diff-test/), [diff-smoke](raw/diff-smoke/), [diff-smoke2](raw/diff-smoke2/) | Available differential-run outputs, including partial smoke runs |
| [perf-full](raw/perf-full/) | Available Phase 6 performance matrix |
| [fdp-char](raw/fdp-char/) | File-level PostgreSQL write characterization, including split CSV |
| [adapt-raw](raw/adapt-raw/), [driver log](raw/adapt-full.log) | Recorded parity run and incomplete original burn stage |
| [adapt-burn2](raw/adapt-burn2/), [driver log](raw/adapt-burn2.log) | Earlier burn fixture with ineffective XID advancement. Retained for provenance; its outcome cannot test the hypothesis. |
| [adapt-burn3](raw/adapt-burn3/), [driver log](raw/adapt-burn3.log) | Corrected burn fixture's recorded rerun. The phase report's discrimination verdict is still open. |

Distinguish page or file counters from device host bytes and NAND media writes. A device or endurance claim must satisfy [Gate E](../plan/README.md); a result in a lower layer cannot substitute for that evidence.
