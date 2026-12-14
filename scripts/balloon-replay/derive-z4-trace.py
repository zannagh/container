#!/usr/bin/env python3
"""Derive the per-sample replay inputs for the balloon replay tests from the z4 LDP trace.

Usage: derive-z4-trace.py TRACE_DIR > Tests/ContainerRuntimeLinuxServerTests/BalloonReplayTraceZ4.swift

TRACE_DIR holds samples.csv and balloon.csv of the z4 run (see its README.md). The output is a
generated Swift file. Every derived column and its assumption is documented in
docs/balloon-replay.md; the short version:

- t: seconds since the controller's `balloon: start` line (tick 0).
- guestMiB (U): guest memory that is not available, without the balloon:
  `free -m` used (= total - available) minus the balloon (vmMiB - z4 target at that moment).
  The meminfo snapshots show the balloon reached its target (MemFree + Cached + anon move by
  the target change), so the target stands in for the balloon size. U is what the workload
  holds, independent of the policy.
- nonCacheMiB: the container cgroup's usage - file, the policy's input: U - kNonCache, with
  kNonCache the median difference at the controller's own log lines.
- fileMiB: page cache the guest would hold given room: buff/cache - slab_reclaimable
  (interpolated between the memory.stat snapshots) - kFile, with kFile the median difference
  to the controller's fileMiB at its log lines.
- inactivePct: inactive share of the file cache, in percent: the controller's log lines
  (fileMiB - activeFileMiB) during bring-up, memory.stat snapshots from Healthy on.
- refaultMiBps: workingset_refault_file rate over the interval that ends at this sample.
- z4TargetMiB: the z4 target in force at this sample.
"""

import csv
import datetime as dt
import math
import os
import statistics
import sys

VM_MIB = 10368


def ts(text):
    return dt.datetime.fromisoformat(text[:26].replace("+0100", ""))


def piecewise(points, sec):
    if sec <= points[0][0]:
        return points[0][1]
    for (sa, pa), (sb, pb) in zip(points, points[1:]):
        if sa <= sec <= sb:
            return pa + (sec - sa) / (sb - sa) * (pb - pa)
    return points[-1][1]


def fit2(xs, ts, ys):
    """Least squares of y = a + b x + c t; returns (b, c, a)."""
    n = len(xs)
    mx, mt, my = sum(xs) / n, sum(ts) / n, sum(ys) / n
    sxx = sum((x - mx) ** 2 for x in xs)
    stt = sum((t - mt) ** 2 for t in ts)
    sxt = sum((x - mx) * (t - mt) for x, t in zip(xs, ts))
    sxy = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    sty = sum((t - mt) * (y - my) for t, y in zip(ts, ys))
    det = sxx * stt - sxt * sxt
    b = (sxy * stt - sty * sxt) / det
    c = (sty * sxx - sxy * sxt) / det
    return b, c, my - b * mx - c * mt


def main(trace):
    events = list(csv.DictReader(open(os.path.join(trace, "balloon.csv"))))
    t0 = ts(events[0]["time"])
    targets = [(0.0, VM_MIB)]
    rows = []
    for e in events:
        sec = (ts(e["time"]) - t0).total_seconds()
        if e["event"] == "target":
            targets.append((sec, int(e["toMiB"])))
            rows.append(
                (sec, int(e["usageMiB"]) - int(e["fileMiB"]), int(e["fileMiB"]), int(e["activeFileMiB"]))
            )

    def target_at(sec):
        value = VM_MIB
        for s, v in targets:
            if s <= sec:
                value = v
        return value

    samples = []
    previous = None
    for r in csv.DictReader(open(os.path.join(trace, "samples.csv"))):
        if not r["guest_used_mib"]:
            continue
        sec = (dt.datetime.fromisoformat(r["time"]) - t0).total_seconds()
        counter = int(r["workingset_refault_file_pages"])
        rate = 0.0
        if previous is not None:
            rate = (counter - previous[1]) * 4 / 1024 / (sec - previous[0])
        previous = (sec, counter)
        target = target_at(sec)
        guest = int(r["guest_used_mib"]) - (VM_MIB - target)
        samples.append([sec, guest, int(r["guest_buffcache_mib"]), rate, target])

    def interp(sec, column):
        for a, b in zip(samples, samples[1:]):
            if a[0] <= sec <= b[0]:
                w = (sec - a[0]) / (b[0] - a[0])
                return a[column] + w * (b[column] - a[column])
        return samples[-1][column] if sec > samples[-1][0] else samples[0][column]

    # memory.stat snapshots: slab_reclaimable (inside buff/cache, not page cache) and the
    # inactive share of the file LRU.
    readings = []
    for r in csv.DictReader(open(os.path.join(trace, "readings.csv"))):
        sec = (dt.datetime.fromisoformat(r["time"]) - t0).total_seconds()
        file_bytes = int(r["memstat_file"])
        readings.append(
            (sec, int(r["memstat_slab_reclaimable"]) / 2**20, 100 * int(r["memstat_inactive_file"]) / file_bytes)
        )

    def slab(sec):
        return piecewise([(s, v) for s, v, _ in readings], sec)

    k_noncache = statistics.median(interp(s, 1) - nc for s, nc, _, _ in rows)
    k_file = statistics.median(interp(s, 2) - slab(s) - f for s, _, f, _ in rows)

    def inactive_pct(sec):
        # Bring-up from the controller's lines (file - activeFileMiB); from Healthy on from
        # memory.stat, because single controller lines right after a trim read as low as 7 %.
        healthy_sec = readings[0][0]
        points = [(s, 100 * (f - a) / f) for s, _, f, a in rows if f > 0 and s < healthy_sec]
        points += [(s, v) for s, _, v in readings]
        return piecewise(points, sec)

    # Fit of the size response over idle (Healthy + 60 s .. before drop_caches): ln(rate) = a - x / L.
    healthy, drop = 1497 + 60, 8780
    xs, hours, ys = [], [], []
    for sec, guest, _, rate, target in samples:
        if healthy <= sec <= drop and rate > 0:
            xs.append(target - guest)
            hours.append(sec / 3600)
            ys.append(math.log(rate))
    slope, slope_t, intercept = fit2(xs, hours, ys)
    length = -1 / slope
    # The rate at x = 2200 at the mean idle time; the time trend stays in the replay's residual.
    at2200 = math.exp(intercept + slope * 2200 + slope_t * statistics.mean(hours))

    out = sys.stdout
    out.write(HEADER)
    out.write("// Generated by scripts/balloon-replay/derive-z4-trace.py from the z4 LDP trace; do not edit.\n")
    out.write(f"// kNonCache = {k_noncache:.0f} MiB, kFile = {k_file:.0f} MiB after slab_reclaimable (medians at the controller's log lines).\n")
    out.write(f"// Idle size response, ln(rate) fitted on x and time: rate = {at2200:.1f} MiB/s * exp(-(x - 2200) / {length:.0f}),\n")
    out.write(f"// x = target - guestMiB; time trend {100 * (math.exp(slope_t) - 1):.0f} %/h.\n\n")
    out.write("enum BalloonReplayTraceZ4 {\n")
    out.write("    /// t (s), guestMiB, nonCacheMiB, fileMiB, inactivePct, refaultMiBps x 10, z4TargetMiB\n")
    out.write("    static let samples: [[Int]] = [\n")
    for sec, guest, buffcache, rate, target in samples:
        values = [
            round(sec),
            guest,
            round(guest - k_noncache),
            max(0, round(buffcache - slab(sec) - k_file)),
            round(inactive_pct(sec)),
            round(rate * 10),
            target,
        ]
        out.write("        [" + ", ".join(str(v) for v in values) + "],\n")
    out.write("    ]\n\n")
    out.write("    /// The z4 controller's target lines: t (s), toMiB.\n")
    out.write("    static let z4Targets: [[Int]] = [\n")
    for sec, value in targets[1:]:
        out.write(f"        [{round(sec)}, {value}],\n")
    out.write("    ]\n}\n")


HEADER = """//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

"""

if __name__ == "__main__":
    main(sys.argv[1])
