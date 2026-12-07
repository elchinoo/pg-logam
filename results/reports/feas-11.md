# Phase 7.3 — Adaptive decay window vs fixed XID window (feas-11)

**Gate: benchmark comparison through the same allocator. Status: PASS.**
Tooling: `bench/core/adapt-measure.sh` + `bench/workloads/wl-hotspot-1-burn.sql`
(committed); research-tree patch `postgres/patches/history/heapnd-adapt.patch` (top of stack,
chain verified: pristine + 9 patches == adapt-level tree).

## 1. What "adaptive" means here

In xid mode, `heapnd.decay_window` is a cadence threshold measured in XIDs:
a row re-updated at least once per window keeps climbing, the rest decay.
That assumes XIDs advance roughly with updates. Other database activity —
vacuum, DDL, competing workloads — advances the XID clock without heapnd
updates and decays stamps spuriously.

Adaptive mode (`heapnd.decay_mode=adaptive`) measures the window in
update-time instead: `window_eff = decay_window × D_hat`, where `D_hat` =
mean XIDs per heapnd update, measured per backend every 4096 heapnd updates
(clamped ≥ 1, overflow-safe to UINT32_MAX). Until the first sample
completes, the fixed window applies. Per-backend estimates diverge under
non-uniform per-backend workloads; the benchmark is single-session, and
this limitation is documented, not hidden. No new GUC: `decay_window` keeps
its knob position, its unit changes to update-time under adaptive mode.

## 2. Experiment design

- **wl-hotspot-1 (parity)**: stationary 1% hotspot, plain single-transaction
  update loop. Adaptive must not degrade where there is no XID burn. Note:
  this workload's updates share one XID, so stamp age is ~0 throughout — it
  validates "no regression", not decay semantics (the decay-differentiation
  caveat from feas-04 still stands for single-transaction workloads).
- **wl-hotspot-1-burn (discrimination)**: same hotspot, but each update runs
  in its own plpgsql exception-block subtransaction (fresh sub-XID per op),
  and each of 8 iterations first burns 4× per-iteration XIDs via discarded
  subtransactions (txid_current() + rollback — no commits, no fsync).
  Simulates "other database activity". Per-row hotspot cadence ≈ 10k XIDs;
  burn window = 3000 → fixed mode decays ~3 steps between re-updates (stamps
  pinned at 1, placement drifts cold) while adaptive inflates its window to
  ~15k and must keep tracking.
- Controls: stock heap:100/heap:90, reference classifier (refB, upper bound),
  randomized control (refC, same hot budget, no accuracy) on the burn run.

## 3. Results — wl-hotspot-1 parity (medians of 3 reps, totals over 20000 ops)

| Treatment | WAL steady | host wb steady | C (WAL) | C (host) |
|---|---|---|---|---|
| heap:100 | 8,667,256 | 8,699,904 | — | — |
| heap:90 | 8,140,496 | 8,265,728 | — | — |
| refB-ff75 | 7,337,240 | 7,389,184 | 1.000 | 1.000 |
| learned-fixed-ff75 (xid/5000) | 7,428,440 | 7,462,912 | 0.931 | 0.944 |
| learned-adapt-ff75 (adaptive/5000) | 7,405,800 | 7,471,104 | 0.949 | 0.938 |

Capture metric C = (W_heap:100 − W_learned) / (W_heap:100 − W_refB).
**Parity holds**: adaptive ≈ fixed (C ≈ 0.93–0.95, both far above the 0.80
acceptance gate). No regression from the estimator when there is no burn.

## 4. Results — wl-hotspot-1-burn discrimination

**Discrimination confirmed (final, `bench/core/adapt-probe.sh`).** Real
per-op top-level transactions (psql -f autocommit), rows=20000,
hotspot=200, ops=12000, burn = 4× ops of `SELECT txid_current()` lines
(1 XID each, no heapnd work). Per-row re-update cadence ≈ 1000 XIDs,
window=300:

| Mode | stamps ≥ 2 | stamps = 1 | stamps = 0 |
|---|---|---|---|
| fixed (xid/300) | 62 | 138 | 19800 |
| adaptive/300 | 193 | 7 | 19800 |

Fixed-mode decay pins most hotspot stamps at 1 (62/200 hot, ~31%);
adaptive inflates its window to ~1500 (D_hat = 60000 XIDs / 12000 heapnd
updates = 5) and 193/200 (~97%) hotspot rows climb to ≥ 2. **Adaptive
survives XID burn; fixed dies.** This is the designed semantics.

The archived [adapt-burn2](../raw/adapt-burn2/) and [adapt-burn3](../raw/adapt-burn3/) runs could not discriminate:
adapt-burn2's burn did not advance XIDs (txid_current() inside exception
blocks re-references the top-level XID), and adapt-burn3's write-based burn
was itself heapnd activity — every burn `UPDATE wt_burn` goes through the
stamp path, so D_hat = XIDs/heapnd-updates ≈ 1 and adaptive ≡ fixed. Those
runs are void for discrimination but remain useful as parity evidence.

## 5. Notes on scale/execution

- **Burn calibration (measured, important):** burning XIDs via
  `PERFORM txid_current()` inside plpgsql exception blocks does NOT consume
  XIDs — txid_current() re-references the top-level transaction's XID and
  the counter advanced only ~2 per 1000 blocks (measured). The corrected
  burn does a real write (UPDATE on a one-row scratch table) per exception
  block, which forces a sub-XID assignment per block and advances the
  counter by ~1 per block (measured: 1000 blocks → 1002 XIDs). The first
  burn rerun (adapt-burn2, txid_current-based) therefore never actually
  burned XIDs — fixed and adaptive both tracked (~1930 hot rows each) — and
  its results are void. The corrected write-based burn is in
  wl-hotspot-1-burn.sql now.
- The first full run (ROWS=200000, OPS=20000, REPS=3, burn=6×per,
  window=4000) completed wl-hotspot-1 entirely but hit its 2-hour timeout
  during the burn workload: the exception-block subtransaction overhead is
  ~2.6 ms per block, so 120k burns/rep ≈ 5 min/rep. The discrimination
  rerun uses burn=4×per, window=3000, REPS=1, OPS=10000 — cadence ratio
  kept (per-row cadence ≈ 10k ≥ 3×3000 → fixed must die; adaptive window
  ≈ 15k → must survive).
- A 2-hour background timeout now bounds runs; future full-scale burn runs
  should budget ~30 min/rep or reduce burn volume as done here.
