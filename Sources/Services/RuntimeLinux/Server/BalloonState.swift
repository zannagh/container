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

/// Controller state carried from tick to tick.
struct BalloonState: Sendable, Equatable {
    /// The target the VM last accepted.
    var current: UInt64
    var lowerSince = 0
    var hold = 0
    var tick = 0
    var lastPgstealDirect: UInt64? = nil
    /// Direct-reclaim pages the controller's own reclaim and shrinks may still cause.
    var ownSteal: UInt64 = 0
    var settleLeft = 0
    /// Direct reclaim beyond the controller's own, per tick, newest last.
    var recentSteal: [UInt64] = []
    /// Ticks since the last pressure tick.
    var sincePressure = 0
    /// Tick of the last pressure deflate, and how many came close after each other.
    var lastDeflateTick: Int? = nil
    var deflateStreak = 0
    /// True from a pressure deflate until the guest stayed quiet for `verifyTicks`.
    var episodeOpen = false
    /// What the guest needed above the computed target when it last went quiet after a
    /// deflate: added to every target until the guest shows it can do with less.
    var correction: UInt64 = 0
    /// What the deflates of the open episode added to the target.
    var episodeAdded: UInt64 = 0
    var lastRefaultFile: UInt64? = nil
    /// Refaulted pages above the baseline, per tick, newest last; cleared with `recentSteal`.
    var recentRefault: [UInt64] = []
    /// Refaulted pages per tick, the last `refaultQuietTicks` ticks, newest last.
    var refaultHistory: [UInt64] = []
    /// Refaults per tick the guest shows whatever the balloon does; only ever falls on its own.
    var refaultBaseline: UInt64 = 0
    /// Ticks since refaults were above `refaultQuietPages`, and how long they have run.
    var sinceRefault = Int.max / 2
    var refaultRunTicks = 0
    /// Refault deflates in this round (since refaults were last quiet or last fell), the rate
    /// the round's first one answered, and the bytes the round added.
    var refaultDeflates = 0
    var refaultReference: UInt64 = 0
    var refaultAdded: UInt64 = 0
    /// Refaulted pages the controller's own reclaim and shrinks may still cause.
    var ownRefault: UInt64 = 0
    var ownRefaultPerTick: UInt64 = 0
    /// The last probe of the correction, whether no deflate answered it yet, and how many
    /// probes in a row a deflate answered.
    var lastProbeTick: Int? = nil
    var probePending = false
    var probeFailures = 0
    /// Budget steps in this round, the level the round's first one answered, the bytes the
    /// round added, and the tick the target last changed for anything but plain growth.
    var budgetSteps = 0
    var budgetReference: UInt64 = 0
    var budgetAdded: UInt64 = 0
    var lastResizeTick = 0
    var lastShrinkTick: Int? = nil
    /// Memory that is not cache, per tick, the last `refaultSettleTicks` ticks (budget only).
    var recentFloor: [UInt64] = []
    var failures = 0
    var disabled = false

    init(vmSize: UInt64) {
        self.current = vmSize
    }
}
