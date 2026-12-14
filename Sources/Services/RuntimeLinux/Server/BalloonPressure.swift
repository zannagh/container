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

/// Which direct reclaim in the guest is real memory pressure, and how far to deflate for it.
///
/// The controller's own actions cause direct reclaim as well: `memory.reclaim` runs in the
/// context of the writer, so kernels without a separate proactive counter count it in
/// `pgsteal_direct`, and inflating the balloon makes the guest's balloon driver reclaim page
/// cache in its allocation path. Reading that as pressure deflates the balloon right after
/// every shrink. So each reclaim and shrink is charged as the controller's own direct
/// reclaim for `settleTicks`, and only what goes beyond it counts.
///
/// Pressure must also be sustained (`pressureTicks` of the last `pressureWindow` ticks,
/// the current one included) before the balloon deflates; the deflate is proportional
/// to what was stolen and capped, and deflates are at least `deflateGapTicks` apart.
enum BalloonPressure {
    static let pageSize: UInt64 = 4096

    /// Records this tick's direct reclaim and returns the pages the controller did not cause.
    @discardableResult
    static func observe(_ sample: BalloonSample, _ state: inout BalloonState, _ settings: BalloonSettings) -> UInt64 {
        let previous = state.lastPgstealDirect
        state.lastPgstealDirect = sample.pgstealDirect
        var delta: UInt64 = 0
        if let previous, sample.pgstealDirect > previous {
            delta = sample.pgstealDirect - previous
        }
        let own = min(delta, state.ownSteal)
        state.ownSteal -= own
        if state.settleLeft > 0 {
            state.settleLeft -= 1
            if state.settleLeft == 0 {
                state.ownSteal = 0
            }
        }
        let excess = delta - own
        let window = max(1, settings.pressureWindow)
        state.recentSteal.append(excess)
        if state.recentSteal.count > window {
            state.recentSteal.removeFirst(state.recentSteal.count - window)
        }
        return excess
    }

    /// True when the current tick and enough of the window show pressure, and the last
    /// deflate is at least `deflateGapTicks` ago.
    static func sustained(_ state: BalloonState, _ settings: BalloonSettings) -> Bool {
        guard let last = state.recentSteal.last, last > settings.directStealPages else {
            return false
        }
        let ticks = state.recentSteal.filter { $0 > settings.directStealPages }.count
        guard ticks >= max(1, settings.pressureTicks) else {
            return false
        }
        if let deflated = state.lastDeflateTick, state.tick - deflated < settings.deflateGapTicks {
            return false
        }
        return true
    }

    /// Deflates by twice the memory stolen in the window, between `minGrow` and `burstGrow`,
    /// then holds. The hold doubles for each deflate that follows the last one within
    /// `quietTicks`, and the level that ran short is remembered so shrinks stay above it.
    static func deflate(wanted: UInt64, state: inout BalloonState, settings: BalloonSettings) -> BalloonDecision {
        let stolen = state.recentSteal.reduce(0, +) * pageSize
        let grow = min(settings.burstGrow, max(settings.minGrow, 2 * stolen))
        let grown = min(settings.vmSize, BalloonPolicy.roundUpMiB(max(wanted, state.current + grow)))
        if let deflated = state.lastDeflateTick, state.tick - deflated <= settings.quietTicks {
            state.deflateStreak += 1
        } else {
            state.deflateStreak = 1
        }
        state.lastDeflateTick = state.tick
        state.hold = holdTicks(streak: state.deflateStreak, settings)
        state.learnedLow = state.current
        state.learnedUntil = state.tick + settings.learnTicks
        state.lowerSince = 0
        state.recentSteal.removeAll()
        state.ownSteal = 0
        state.settleLeft = 0
        return BalloonDecision(target: grown > state.current ? grown : nil, reason: .burst)
    }

    /// `holdTicks` doubled once per deflate in the streak after the first, at most `maxHoldTicks`.
    static func holdTicks(streak: Int, _ settings: BalloonSettings) -> Int {
        let cap = max(settings.holdTicks, settings.maxHoldTicks)
        var hold = settings.holdTicks
        var doublings = streak - 1
        while doublings > 0, hold < cap {
            hold *= 2
            doublings -= 1
        }
        return min(hold, cap)
    }

    /// Charges the direct reclaim that `decision` will cause in the guest (the pages it
    /// reclaims and the pages a shrink takes, plus one threshold of slack) as the
    /// controller's own for the next `settleTicks` ticks.
    static func charge(_ decision: BalloonDecision, _ state: inout BalloonState, _ settings: BalloonSettings) {
        guard settings.settleTicks > 0 else {
            return
        }
        var bytes = decision.reclaimBytes ?? 0
        if let target = decision.target, target < state.current {
            bytes += state.current - target
        }
        guard bytes > 0 else {
            return
        }
        state.ownSteal += bytes / pageSize + settings.directStealPages
        state.settleLeft = settings.settleTicks
    }
}
