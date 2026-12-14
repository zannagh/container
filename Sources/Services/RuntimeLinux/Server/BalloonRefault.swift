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

/// Page cache refaults: how fast the guest re-reads file pages it dropped a short while ago.
///
/// When the balloon squeezes the guest below its file working set, the guest does not need
/// direct reclaim to cope: kswapd drops the pages in the background and the workload reads
/// them again, over and over (thrash). `workingset_refault_file` counts exactly those reads.
/// Refaults above `refaultPages` per tick count as pressure (see `BalloonPressure`); above
/// `refaultQuietPages` they keep the controller from shrinking, trimming or probing the
/// correction down. Pages a shrink dropped and the guest reads back within `settleTicks` (at
/// most a `settleTicks`-th of them per tick) are the controller's own, as with direct reclaim:
/// no pressure, though they still keep it from shrinking further.
///
/// A child cgroup at its own limit refaults at any balloon size. So refaults are measured
/// above a baseline. After `maxRefaultDeflates` refault deflates the controller checks whether
/// they helped: if the rate fell by a quarter, or they added less room than two ticks of
/// refaults, it keeps answering; if not, the rate is not the
/// balloon's doing, it becomes the baseline, and what those deflates added is not learned into
/// the correction. Refaults that run for `refaultSettleTicks` without pressure become the
/// baseline as well. The baseline is the 90th percentile of the last `refaultQuietTicks`
/// ticks, and falls to their highest rate as soon as that is lower.
enum BalloonRefault {
    /// Records this tick's refaults and returns the pages above the baseline.
    @discardableResult
    static func observe(_ sample: BalloonSample, _ state: inout BalloonState, _ settings: BalloonSettings) -> UInt64 {
        let previous = state.lastRefaultFile
        state.lastRefaultFile = sample.refaultFile
        var delta: UInt64 = 0
        if let previous, sample.refaultFile > previous {
            delta = sample.refaultFile - previous
        }
        let raw = delta
        let own = min(delta, state.ownRefault, state.ownRefaultPerTick)
        state.ownRefault -= own
        delta -= own
        state.refaultHistory.append(delta)
        let kept = max(1, settings.refaultQuietTicks)
        if state.refaultHistory.count > kept {
            state.refaultHistory.removeFirst(state.refaultHistory.count - kept)
        }
        state.refaultBaseline = min(state.refaultBaseline, state.refaultHistory.max() ?? 0)
        let level = state.refaultBaseline + 2 * settings.refaultBudgetPages
        let excess = delta > level ? delta - level : 0
        state.recentRefault.append(excess)
        // The controller's own refaults are no pressure, but they still keep it from shrinking further.
        if raw > state.refaultBaseline + settings.refaultQuietPages {
            state.sinceRefault = 0
            state.refaultRunTicks += 1
        } else {
            state.sinceRefault += 1
        }
        if !running(state, settings) {
            state.refaultRunTicks = 0
            state.refaultDeflates = 0
            state.refaultAdded = 0
        }
        if state.refaultRunTicks >= settings.refaultSettleTicks, settings.refaultSettleTicks > 0,
            !BalloonBudget.enabled(settings)
        {
            adoptBaseline(&state, settings)
        }
        return excess
    }

    /// True while refaults ran above `refaultQuietPages` within the last `refaultQuietTicks` ticks.
    static func running(_ state: BalloonState, _ settings: BalloonSettings) -> Bool {
        if BalloonBudget.enabled(settings) {
            return BalloonBudget.busy(state, settings)
        }
        return state.sinceRefault < settings.refaultQuietTicks
    }

    /// Mean refaulted pages per tick (net of the controller's own) over the pressure window.
    static func rate(_ state: BalloonState, _ settings: BalloonSettings) -> UInt64 {
        let recent = state.refaultHistory.suffix(BalloonPressure.window(settings))
        return recent.reduce(0, +) / UInt64(max(1, recent.count))
    }

    /// Whether to deflate for sustained pressure. Pressure that is mostly direct reclaim, or
    /// refault pressure before `maxRefaultDeflates` refault deflates, is always answered. After
    /// them, refaults that fell by a quarter since the first start a new round, and so do
    /// refaults while the round added less room than two ticks of them (a loop over a set that
    /// does not fit refaults all of it until all of it fits) and the VM has room left. Refaults that more room did not
    /// lower become the baseline, and the room those deflates added is not learned.
    static func answer(_ state: inout BalloonState, _ settings: BalloonSettings) -> Bool {
        let ticks = BalloonPressure.window(settings)
        let steal = state.recentSteal.suffix(ticks).filter { $0 > settings.directStealPages }.count
        // With a budget, a round is as long as a budget round and only a fall under an eighth
        // counts as no response: where room helps weakly, two deflates lower refaults by less
        // than a quarter, and a baseline taken then swallows what room would fix.
        let budget = BalloonBudget.enabled(settings)
        let round = budget ? max(1, settings.budgetRoundSteps) : max(0, settings.maxRefaultDeflates)
        guard 2 * steal <= ticks, state.refaultDeflates >= round else {
            return true
        }
        let current = rate(state, settings)
        if budget ? current * 8 < state.refaultReference * 7 : current * 4 < state.refaultReference * 3 {
            state.refaultDeflates = 0
            state.refaultAdded = 0
            return true
        }
        if state.refaultAdded < 2 * current * BalloonPressure.pageSize, state.current < settings.vmSize {
            return true
        }
        if BalloonBudget.growing(state, settings) {
            state.refaultDeflates = 0
            state.refaultAdded = 0
            return true
        }
        state.episodeAdded -= min(state.episodeAdded, state.refaultAdded)
        state.refaultAdded = 0
        adoptBaseline(&state, settings)
        return false
    }

    /// Called by a refault deflate before it grows by `added` bytes: the first of a round
    /// records the rate it answers.
    static func deflated(added: UInt64, _ state: inout BalloonState, _ settings: BalloonSettings) {
        if state.refaultDeflates == 0 {
            state.refaultReference = rate(state, settings)
        }
        state.refaultDeflates += 1
        state.refaultAdded += added
        state.refaultRunTicks = 0
    }

    /// Takes the 90th percentile of the last `refaultQuietTicks` ticks as the baseline:
    /// refaults at that level are not the balloon's doing. With a budget, the median: the
    /// budget already leaves room for the peaks, and a p90 would let them pass as quiet.
    static func adoptBaseline(_ state: inout BalloonState, _ settings: BalloonSettings) {
        let sorted = state.refaultHistory.sorted()
        let share = BalloonBudget.enabled(settings) ? 5 : 9
        let level = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, sorted.count * share / 10)]
        state.refaultBaseline = max(state.refaultBaseline, level)
        state.recentRefault = state.recentRefault.map { _ in 0 }
        state.sinceRefault = 0
        state.refaultRunTicks = 0
    }
}
