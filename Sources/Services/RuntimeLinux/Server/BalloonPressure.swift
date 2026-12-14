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
/// the current one included) before the balloon deflates, and at a level the guest was
/// proven quiet at it must last `persistTicks` (see `BalloonCorrection`); the deflate is
/// proportional to what was stolen and capped, and deflates are at least `deflateGapTicks` apart.
///
/// Refaults above their baseline count as pressure as well (see `BalloonRefault`): a tick is
/// a pressure tick when either signal passes its threshold.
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
                state.ownRefault = 0
            }
        }
        let excess = delta - own
        state.recentSteal.append(excess)
        let refault = BalloonRefault.observe(sample, &state, settings)
        let kept = max(window(settings), 2 * settings.persistTicks)
        if state.recentSteal.count > kept {
            state.recentSteal.removeFirst(state.recentSteal.count - kept)
        }
        if state.recentRefault.count > kept {
            state.recentRefault.removeFirst(state.recentRefault.count - kept)
        }
        let pressure = excess > settings.directStealPages || refault > settings.refaultPages
        state.sincePressure = pressure ? 0 : state.sincePressure + 1
        return excess
    }

    static func window(_ settings: BalloonSettings) -> Int {
        max(1, settings.pressureWindow)
    }

    /// Pressure ticks among the last `ticks` ticks: direct reclaim or refaults past their threshold.
    static func pressureTicks(in ticks: Int, _ state: BalloonState, _ settings: BalloonSettings) -> Int {
        zip(state.recentSteal.suffix(ticks), state.recentRefault.suffix(ticks))
            .filter { $0 > settings.directStealPages || $1 > settings.refaultPages }.count
    }

    /// Refault-only pressure ticks among the last `ticks` ticks.
    static func refaultTicks(in ticks: Int, _ state: BalloonState, _ settings: BalloonSettings) -> Int {
        zip(state.recentSteal.suffix(ticks), state.recentRefault.suffix(ticks))
            .filter { $0 <= settings.directStealPages && $1 > settings.refaultPages }.count
    }

    /// True when the current tick shows pressure, and enough of the window: `pressureTicks`
    /// of the last `pressureWindow` ticks, and at a proven level also `persistTicks` of the
    /// last `2 * persistTicks`. The last deflate must be at least `deflateGapTicks` ago.
    static func sustained(_ state: BalloonState, _ settings: BalloonSettings) -> Bool {
        guard pressureTicks(in: 1, state, settings) == 1,
            pressureTicks(in: window(settings), state, settings) >= max(1, settings.pressureTicks)
        else {
            return false
        }
        if let deflated = state.lastDeflateTick, state.tick - deflated < settings.deflateGapTicks {
            return false
        }
        if BalloonCorrection.proven(state), settings.persistTicks > 0 {
            return pressureTicks(in: 2 * settings.persistTicks, state, settings) >= settings.persistTicks
        }
        return true
    }

    /// Deflates by twice the memory stolen in the window and refaulted in its refault pressure
    /// ticks, between `minGrow` and
    /// `burstGrow`, opens an episode and holds. The hold doubles for each deflate of the same
    /// episode that follows the last one within `quietTicks`; a deflate never shortens a running hold.
    static func deflate(wanted: UInt64, state: inout BalloonState, settings: BalloonSettings) -> BalloonDecision {
        let ticks = window(settings)
        let refaulted = state.recentRefault.suffix(ticks).filter { $0 > settings.refaultPages }.reduce(0, +)
        let pages = state.recentSteal.suffix(ticks).reduce(0, +) + refaulted
        let refault = 2 * refaultTicks(in: ticks, state, settings) > pressureTicks(in: ticks, state, settings)
        var cap = settings.burstGrow
        if refault, BalloonBudget.enabled(settings), settings.budgetStep > 0 {
            // A budget round is longer: smaller steps keep it from walking to the full VM on
            // refaults no size removes.
            cap = min(cap, max(settings.minGrow, settings.budgetStep))
        }
        let grow = min(cap, max(settings.minGrow, 2 * pages * pageSize))
        let grown = min(settings.vmSize, BalloonPolicy.roundUpMiB(max(wanted, state.current + grow)))
        if refault {
            BalloonRefault.deflated(added: grown > state.current ? grown - state.current : 0, &state, settings)
        }
        BalloonCorrection.probeAnswered(&state, settings)
        if state.episodeOpen, let deflated = state.lastDeflateTick, state.tick - deflated <= settings.quietTicks {
            state.deflateStreak += 1
        } else {
            state.deflateStreak = 1
        }
        if !state.episodeOpen {
            state.episodeAdded = 0
        }
        state.episodeAdded += grown > state.current ? grown - state.current : 0
        state.episodeOpen = true
        state.lastDeflateTick = state.tick
        state.lastResizeTick = state.tick
        state.hold = max(state.hold, holdTicks(streak: state.deflateStreak, settings))
        state.lowerSince = 0
        state.recentSteal.removeAll()
        state.recentRefault.removeAll()
        state.ownSteal = 0
        state.ownRefault = 0
        state.settleLeft = 0
        return BalloonDecision(target: grown > state.current ? grown : nil, reason: refault ? .refault : .burst)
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
    /// controller's own for the next `settleTicks` ticks. A shrink also charges the pages it
    /// takes as refaults: the guest reading them back once is the controller's own doing.
    /// Trims are not: they take only inactive cache, and reading that back is a real signal.
    static func charge(_ decision: BalloonDecision, _ state: inout BalloonState, _ settings: BalloonSettings) {
        guard settings.settleTicks > 0 else {
            return
        }
        var shrunk: UInt64 = 0
        if let target = decision.target, target < state.current {
            shrunk = state.current - target
        }
        let bytes = (decision.reclaimBytes ?? 0) + shrunk
        guard bytes > 0 else {
            return
        }
        state.ownSteal += bytes / pageSize + settings.directStealPages
        if shrunk > 0 {
            state.ownRefault = shrunk / pageSize
            state.ownRefaultPerTick = state.ownRefault / UInt64(settings.settleTicks)
        }
        state.settleLeft = settings.settleTicks
    }
}
