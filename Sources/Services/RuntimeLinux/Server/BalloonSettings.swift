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
    /// Direct-reclaim pages per tick that count as a stall (10 MiB of 4 KiB pages).
    var directStealPages: UInt64 = 2560
    /// Extra memory granted on a stall.
    var burstGrow: UInt64 = 512 * mib
    /// Ticks without shrink or trim after a stall (60 s at 2 s ticks).
    var holdTicks = 30
    /// Failed target changes in a row after which the controller turns itself off.
    var maxFailures = 3
}
