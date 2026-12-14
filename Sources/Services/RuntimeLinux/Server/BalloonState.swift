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
    var failures = 0
    var disabled = false

    init(vmSize: UInt64) {
        self.current = vmSize
    }
}
