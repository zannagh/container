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
    /// Failed target changes in a row after which the controller turns itself off.
    var maxFailures = 3
}
