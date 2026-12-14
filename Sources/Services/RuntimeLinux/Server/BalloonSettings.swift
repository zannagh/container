//===----------------------------------------------------------------------===//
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

/// Per-container controller settings, in bytes unless the name says otherwise.
struct BalloonSettings: Sendable, Equatable {
    static let mib: UInt64 = 1 << 20

    /// The VM's full memory size; the balloon never targets more.
    var vmSize: UInt64
    /// Smallest target (class floor, at least the Virtualization.framework minimum).
    var floor: UInt64
    var headroom: UInt64
    var cacheKeep: UInt64
    var maxCache: UInt64
    /// Largest single shrink step (0: no cap).
    var shrinkStep: UInt64
    var guestOverhead: UInt64 = 128 * mib
    var interval: Duration = .seconds(2)
    /// Ticks the lower target must hold before the controller shrinks.
    var shrinkTicks = 3
    /// Every this many ticks the controller trims page cache above the allowance.
    var reclaimEveryTicks = 5
    /// Differences below this do not shrink the VM or trigger a reclaim.
    var deadband: UInt64 = 64 * mib
    /// Direct-reclaim pages per tick, beyond what the controller caused itself,
    /// that count as a pressure tick (10 MiB of 4 KiB pages).
    var directStealPages: UInt64 = 2560
    /// Pressure ticks within the last `pressureWindow` ticks that make pressure sustained.
    var pressureTicks = 3
    var pressureWindow = 5
    /// Largest deflate for sustained pressure.
    var burstGrow: UInt64 = 512 * mib
    /// Smallest deflate for sustained pressure; in between it is twice the stolen memory.
    var minGrow: UInt64 = 128 * mib
    /// Ticks between two pressure deflates (10 s).
    var deflateGapTicks = 5
    /// Ticks without shrink or trim after a deflate (60 s); doubles for each deflate
    /// of the same episode that follows the previous one within `quietTicks`, up to
    /// `maxHoldTicks`. A deflate never shortens a running hold.
    var holdTicks = 30
    var maxHoldTicks = 450
    var quietTicks = 300
    /// Ticks without pressure after a deflate that close the episode (30 s): the streak
    /// ends and what the VM holds above the computed target becomes the correction.
    /// 0 turns learning off.
    var verifyTicks = 15
    /// Once a correction was learned and the episode closed, pressure ticks among the last
    /// `2 * persistTicks` needed before the next deflate (10 of 40 s): short bursts of direct
    /// reclaim at a size the guest was quiet at are cold cache going, not a shortage.
    var persistTicks = 10
    /// Ticks in which direct reclaim up to what the controller reclaimed or shrank
    /// counts as its own and not as pressure (20 s).
    var settleTicks = 10
    /// Ticks after the last deflate at which, and every this many ticks after which, the
    /// correction is halved, at least by `fineStep` (30 min): a probe whether the guest still needs it.
    var learnTicks = 900
    /// Smallest shrink step near the target when steps are capped, and smallest probe step.
    var fineStep: UInt64 = 128 * mib
    /// Refaulted page cache pages per tick, above the baseline, that count as a pressure tick
    /// (32 MiB, 16 MiB/s at 2 s ticks): the guest re-reads file pages it just dropped.
    var refaultPages: UInt64 = 8192
    /// Refaulted pages per tick, above the baseline, up to which refaults are quiet (4 MiB).
    /// While they are not, the controller neither shrinks, trims nor probes the correction.
    var refaultQuietPages: UInt64 = 1024
    /// Ticks below `refaultQuietPages` that make refaults quiet again (2 min).
    var refaultQuietTicks = 60
    /// Refault deflates in a round; if the refault rate did not fall by a quarter over them it
    /// is not the balloon's doing (a child cgroup at its limit) and becomes the baseline.
    var maxRefaultDeflates = 2
    /// Ticks refaults may run without pressure before their level becomes the baseline (5 min).
    var refaultSettleTicks = 150
    /// Space above the active file list (and memory that is not cache) that the target never
    /// goes below; nil turns the working set floor off. Nodes only (see `BalloonLabels`): a
    /// service's small headroom would turn it into half its active cache on top of the target.
    var workingSetMargin: UInt64? = nil
    static let nodeWorkingSetMargin: UInt64 = 128 * mib
    /// A probe that a deflate answers within `learnTicks` doubles the time to the next one,
    /// at most this many times (4 h).
    var maxProbeBackoff = 3
    /// Idle refaults per tick (mean over `refaultQuietTicks`, above the baseline) a node accepts
    /// as the price of its size; 0 keeps the z4 rules. See `BalloonBudget`. Nodes only.
    var refaultBudgetPages: UInt64 = 0
    /// 96 MiB per tick, `BalloonConfig.defaultNodeRefaultBudgetMiB`.
    static let nodeRefaultBudgetPages: UInt64 = 96 * 256
    /// Room one budget step adds and learns.
    var budgetStep: UInt64 = 256 * mib
    /// Budget steps after which a level that fell by less than an eighth is not the balloon's:
    /// 4 x 256 MiB still lowers it by a third where the size response is weakest on the z4 trace.
    var budgetRoundSteps = 4
    /// Growth of memory that is not cache over `refaultSettleTicks` that marks bring-up (or a
    /// workload growing): with a budget, no refault baseline is adopted then.
    var bringUpGrowth: UInt64 = 256 * mib
    /// Test only: the target the balloon is pinned to; the controller then never moves it.
    var fixedTarget: UInt64? = nil
    /// Failed target changes in a row after which the controller turns itself off.
    var maxFailures = 3
}
