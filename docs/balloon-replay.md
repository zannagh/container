# Balloon replay: the z4 LDP trace through the policy

The replay tests (`Tests/ContainerRuntimeLinuxServerTests/BalloonReplay*.swift`) feed the balloon policy the guest behaviour recorded on a 10 GiB k3s node running the 41-app LDP stack under z4 (2026-12-14, 13:47-16:20). A guest model calibrated on the same trace answers the policy's targets. They are level 1 of the test ladder: replay, then a synthetic VM, then the LDP as acceptance.

```
BALLOON_REPLAY_PRINT=1 swift test --filter BalloonReplayTests/printTable          # table, 5 seeds, both size responses
BALLOON_REPLAY_PRINT=1 BALLOON_REPLAY_TIMELINE=1 swift test --filter BalloonReplayTests/printTable   # plus replayed balloon logs
```

## Inputs (`scripts/balloon-replay/derive-z4-trace.py` → `BalloonReplayTraceZ4.swift`)

The script reads `samples.csv` (30 s), `balloon.csv` (controller events) and `readings.csv` (memory.stat snapshots). Per sample:

| Column | Derivation | Assumption |
|---|---|---|
| `guestMiB` (U) | `free -m` used (= total − available) − (vmMiB − z4 target) | The balloon was at its target. The meminfo snapshots support this within ~30 MiB: at 14:27 and 16:12, MemFree + anon move by 1013 MiB where the target moved by 1019. The footprint lags ~3 min after a shrink; the model's 256 MiB/tick inflate does not capture that. |
| `nonCacheMiB` | U − 357 | The container cgroup's usage − file, the policy's input. 357 is the median difference at the controller's own log lines. They scatter ±150 MiB. |
| `fileMiB` | buff/cache − slab_reclaimable − 182 | Slab is interpolated between the snapshots: 523 MiB at Healthy, ~96 later; bring-up is held at the first snapshot. 182 is the median remaining difference to the controller's fileMiB. In idle the cache stays at ~1.8 GiB whether the guest has 0.2 or 1.1 GiB free. |
| `inactivePct` | Bring-up: the controller's lines (fileMiB − activeFileMiB). From Healthy on: memory.stat (25-30%). | Single controller lines right after a trim read as low as 7%. |
| `refaultMiBps` | workingset_refault_file delta / interval | Constant over the interval that ends at the sample. |
| `z4TargetMiB` | the z4 target in force | |

Ticks are 2 s. Values are interpolated linearly between samples.

## Guest model (`BalloonReplayModel`, `BalloonReplayGuest`)

**Size response.** Over idle, the refault rate falls with x = guest size − U. ln(rate) is fitted on x and on time, over every idle sample from Healthy + 60 s until drop_caches. That gives `rate = 46.6 · exp(−(x − 2200) / 1401)` MiB/s and a −17 %/h time trend, which stays in the residual.

This is the weakest part of the model:
- **Two clusters.** The idle samples sit at x 2.0-2.4 and 2.9-3.3 GiB, nothing in between.
- **No x dependence inside the high cluster.** The rate there falls with time instead (30 → 19 MiB/s at x ≈ 3.1-3.2 GiB).
- **The target steps imply a weaker response.** 15:17:26 (8511 → 9535): 45 → 30 MiB/s, which means L ≈ 2300. 14:20:43 (→ 8838) changed the plateau hardly at all. After 14:23:10 (→ 8481) the rate climbed over 3-5 minutes.

Size is a real driver (15:17 shows it), but how strong it is remains uncertain. Every result below is replayed at L = 1401 (the fit) and at L = 2300 (the steps).

**Cliff.** Below x = 2000 MiB the hot set no longer fits. Refaults rise linearly, with the slope solved so that x = 1700 gives z3's ~460 MiB/s. There is no z3 trace, and nothing pins down x = 1700: z3's footprint allows 1350-2050. The one z4 sample below 2000 (x 1978) shows 54 MiB/s where the model gives ~70. The z3 replay's thrash size is put in by this, not predicted, and any policy that goes below x ≈ 2178 is tested against a guess.

**Replayed rate.** The replayed rate is `max(0, recorded − f(x under z4) + f(x replayed))` times a per-tick factor. Replaying z4's own sizes gives the recording back. What the workload did on its own stays additive in MiB/s whatever the size: bring-up waves, the slow fall, drop_caches, bursts. Above z4's sizes, 23 of ~220 idle samples clip at 0 before noise; that lifts the stock mean.

**Lag.** Refaults follow a squeeze at once and relax over 15 ticks when room returns.

**Re-reads after shrinks and trims.** What leaves the cache comes partly back within ~8 ticks: the reclaimed bytes, plus the part of a target step that free memory does not cover. The share is `min(0.75, 0.15 + 0.6 · exp(−(x − 2500)/700))`, from four shrinks:

| Shrink | Dropped | Read back |
|---|---|---|
| 13:50:04 (bring-up) | ~720 MiB | 42 MiB |
| 13:52:23 (bring-up) | ~1000 MiB | 196 MiB |
| 14:13:38 | — | ~440 MiB |
| 14:20:43 | ~960 MiB | ~725 MiB within 9 s |

These are four points for a four-parameter curve, and the 14:13 point partly counts the size step again. This part is tuned more than measured.

**Per-tick noise.** Each tick gets an independent log-normal factor, σ = 0.5. It is weakly identified: z4's baselines are bring-up p90s carried forward, not idle spread. It also favours averaging policies: z5's 2-minute mean averages it away, while z4's per-tick excess does not.

**Other parts.**
- The balloon inflates 256 MiB per tick and deflates at once.
- The cache fits what is left. kswapd drops up to 192 MiB per tick; the rest is direct reclaim.
- Direct reclaim is otherwise 1% of refaults (trace: 0.3-0.7%).
- Trims count as direct reclaim.
- OOM: less than 64 MiB left after U and the 298 MiB the guest never sees.

## What the replay reproduces, and what not

- **z4 (seed 1, L = 1401):**
  - first refault deflate at 13:58:55 (real: 13:58:59);
  - bring-up rounds set a baseline of 159-211 MiB/tick (real: 152-207), and 26-41 MiB/s of idle re-reads pass as quiet under it;
  - refault deflates at 15:08 and 15:17:25 (real: 15:17:26, from the recorded 116 MiB/s burst);
  - the correction climbs 624 → 1336 → 2112 MiB (real: 512 → 1536 → 2170, the last after drop_caches).

  Across seeds the idle mean is 8.72-9.43 GiB at 26-41 MiB/s (real: 8.81 GiB target mean at 37.6 MiB/s). The tests require the shape in most seeds, not all.
- **z4, not matched:**
  - The bring-up shrinks come faster than real (three 512 MiB steps at 13:47, where z4 waited). Free memory covers them, so the model charges no re-read; the real wait remains unexplained.
  - The replayed z4 deflates more in idle than the real one (4 against 1 refault + 1 burst).
- **z3:** shrinks blind into the cliff during bring-up, learns a 1067 MiB correction from burst deflates, halves it 30 minutes later and then thrashes at 270-380 MiB/s with no refault deflate. The thrash starts ~9 idle minutes in, not ~30, and its size is the cliff calibration.
- **Not modelled:**
  - *kswapd with free memory.* kswapd steals 18-20 MiB/s with 0.9-1.1 GiB free (90/120 min). Extra room never became cache (buff/cache ~2.0 GiB at both sizes). The mechanism behind f(x) is unknown; watermark boosting after balloon fragmentation is one candidate. Extrapolating f outside x 2.2-3.3 GiB is a guess.
  - *Host CPU.* It does not follow refaults: 74-78% at 50 MiB/s, 65-85% at 20 MiB/s, matching the guest's own `kubectl top node` of 600-900 millicores. So 35 against 39 MiB/s costs nothing observable. "Stock idle CPU near 0" conflicts with that load; the replay cannot check it.
  - *Stock.* No stock run recorded refaults. The full-VM refault rate in the table is the extrapolated fit.
  - *SimulatedGuest disagrees with the trace.* `SimulatedGuest` re-reads every MiB the hot set is short every tick. The trace's guest pays ~50 MiB/s at z4's low size with the same cache size it has at 9.5 GiB.

## Result

Idle = Healthy + 15 min until drop_caches (14:27-16:13). Means over 5 seeds (range in brackets). Size is the guest size (target) in GiB. Refaults in MiB/s.

| Variant | L | Idle size | Idle refaults | Peak minute | Refault / burst deflates | Baseline | OOM |
|---|---|---|---|---|---|---|---|
| stock (no balloon) | 1401 | 10.12 | 15.7 | 80 | 0 / 0 | – | 0 |
| z3 | 1401 | 8.00 | 332 (269-382) | 651 | 0 / 4.6 | – | 0 |
| z4 | 1401 | 9.01 (8.72-9.43) | 35.8 (26-41) | 156 | 4.0 / 0 | up to 366 MiB/tick | 0 |
| z5 default (budget 96 MiB/tick) | 1401 | 9.40 (9.35-9.51) | 29.1 (27-30) | 93 | 0.4 / 0 | none | 0 |
| z5, budget 128 | 1401 | 8.99 (8.96-9.00) | 38.9 (38-40) | 103 | 0 / 0 | none | 0 |
| stock | 2300 | 10.12 | 20.4 | 85 | 0 / 0 | – | 0 |
| z4 | 2300 | 8.99 (8.76-9.46) | 38.9 (29-45) | 153 | 4.8 / 0 | up to 609 MiB/tick | 0 |
| z5 default | 2300 | 9.71 (9.59-9.86) | 28.4 (26-30) | 87 | 0.8 / 0 | none, 5.4 returns to full | 0 |
| z5, budget 128 | 2300 | 9.06 (9.02-9.11) | 39.1 (38-40) | 98 | 0 / 0 | none | 0 |
| z5, budget 64 | 1401 | 10.01 | 19.3 | 84 | 1.6 / 0 | none | 0 |

**What the replay supports.**
- At a 128 MiB/tick budget, z5 holds z4's footprint without a baseline, without idle deflates and without a correction ratchet, the same in every seed and at both size responses. Its idle re-reads are then z4's level, not lower. On this trace, footprint and idle re-reads trade along one curve, and the budget picks the point on it.
- The default, 96 MiB/tick, takes ~0.4 GiB more than z4 for ~7 MiB/s fewer re-reads, and answers a recorded burst now and then with a deflate. At the weaker size response it sits near the top of the VM (9.6-9.9 GiB), so such a deflate can reach the full size.

**What it does not support.**
- *Whether idle re-reads under 5 MiB/s are reachable at all.* The fit puts the full VM at 15-20 MiB/s, but that is an extrapolation of a weakly identified, time-confounded response. The stock LDP run recorded no refaults.
- *Whether 35-40 MiB/s of re-reads cost anything.* Host CPU in the trace says they do not.
