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

/// The idle refault budget (z5, nodes only): refaults that respond to room are a price, not
/// a baseline.
///
/// On a k3s node the page cache refault rate falls smoothly with the room the balloon leaves
/// (z4 LDP trace: about 50 MiB/s at 2.2 GiB above what the guest holds, 20 at 3.2, 10 at 3.7,
/// back up within a minute after a squeeze). No size makes it 0 below the full VM. z4 took the
/// bring-up refaults as a baseline and let everything under it pass as quiet. With a budget the
/// controller instead measures the refault level, the mean over `refaultQuietTicks` above the
/// baseline (which only refaults that more room did not lower can set), and:
/// - stops shrinking, trimming and probing at three quarters of the budget, and learns that size;
/// - below half the budget takes `fineStep` of room back once per window;
/// - above the budget grows by `budgetStep` and learns it, once per window;
/// - when `budgetRoundSteps` such steps did not lower the level by an eighth, the refaults are
///   not the balloon's: their median becomes the baseline and the steps are given back.
enum BalloonBudget {
    static func enabled(_ settings: BalloonSettings) -> Bool {
        settings.refaultBudgetPages > 0
    }

    /// Keeps the last `refaultSettleTicks` floors (memory that is not cache).
    static func record(_ floor: UInt64, _ state: inout BalloonState, _ settings: BalloonSettings) {
        guard enabled(settings) else {
            return
        }
        state.recentFloor.append(floor)
        let kept = max(1, settings.refaultSettleTicks)
        if state.recentFloor.count > kept {
            state.recentFloor.removeFirst(state.recentFloor.count - kept)
        }
    }

    /// True while memory that is not cache grew by more than `bringUpGrowth` over the window:
    /// bring-up or a growing workload, whose refaults rise whatever room they get. No baseline then.
    static func growing(_ state: BalloonState, _ settings: BalloonSettings) -> Bool {
        guard enabled(settings), let last = state.recentFloor.last, let low = state.recentFloor.min() else {
            return false
        }
        return last > low + settings.bringUpGrowth
    }

    /// Mean refaulted pages per tick over the history (net of the controller's own), above the baseline.
    static func level(_ state: BalloonState) -> UInt64 {
        guard !state.refaultHistory.isEmpty else {
            return 0
        }
        let mean = state.refaultHistory.reduce(0, +) / UInt64(state.refaultHistory.count)
        return mean > state.refaultBaseline ? mean - state.refaultBaseline : 0
    }

    /// True while the level is at three quarters of the budget or more: no shrink, trim or probe.
    static func busy(_ state: BalloonState, _ settings: BalloonSettings) -> Bool {
        level(state) >= settings.refaultBudgetPages * 3 / 4
    }

    /// Called when `busy` holds a shrink back within two windows of the last shrink: the
    /// refaults are that shrink's price, so the size the guest is at is what it needs and the
    /// correction takes it up (`wanted` is the corrected target). Refaults with no shrink
    /// before them (bring-up, a job) only hold.
    static func settle(wanted: UInt64, state: inout BalloonState, settings: BalloonSettings) {
        guard state.current > wanted + settings.deadband, let shrunk = state.lastShrinkTick,
            state.tick - shrunk <= 2 * max(1, settings.refaultQuietTicks)
        else {
            return
        }
        state.correction += state.current - wanted
        state.lastProbeTick = state.tick
    }

    /// The budget step when the level ran above the budget for a full window since the last
    /// change of size, or nil.
    static func grow(wanted: UInt64, state: inout BalloonState, settings: BalloonSettings) -> BalloonDecision? {
        let window = max(1, settings.refaultQuietTicks)
        if level(state) < settings.refaultBudgetPages / 2 {
            state.budgetSteps = 0
            state.budgetAdded = 0
        }
        guard enabled(settings), state.hold == 0, !state.episodeOpen, state.refaultHistory.count >= window,
            state.tick - state.lastResizeTick >= window, level(state) > settings.refaultBudgetPages,
            state.current < settings.vmSize
        else {
            return nil
        }
        if state.budgetSteps >= max(1, settings.budgetRoundSteps) {
            guard level(state) * 8 < state.budgetReference * 7 || growing(state, settings) else {
                giveBack(&state)
                return nil
            }
            state.budgetSteps = 0
            state.budgetAdded = 0
        }
        if state.budgetSteps == 0 {
            state.budgetReference = level(state)
        }
        let grown = min(settings.vmSize, max(wanted, state.current + settings.budgetStep))
        let added = grown - min(grown, state.current)
        if grown > wanted {
            state.correction += grown - wanted
        }
        state.budgetSteps += 1
        state.budgetAdded += added
        state.lastProbeTick = state.tick
        return BalloonDecision(target: grown, reason: .budget)
    }

    /// Takes `fineStep` off the correction once per window while the level stays below a
    /// half the budget: room the guest does not use goes back step by step, so the
    /// controller finds the size where refaults start to cost from both sides.
    static func probe(_ state: inout BalloonState, _ settings: BalloonSettings) {
        let window = max(1, settings.refaultQuietTicks)
        let since = state.tick - max(state.lastResizeTick, state.lastProbeTick ?? 0)
        // A pressure deflate means a probe went over the edge: wait the probe interval (doubled
        // for each probe a deflate answered) before taking room again.
        let sinceDeflate = state.lastDeflateTick.map { state.tick - $0 } ?? Int.max
        guard state.correction > 0, since >= window, state.refaultHistory.count >= window,
            level(state) < settings.refaultBudgetPages / 2,
            sinceDeflate >= BalloonCorrection.probeInterval(state, settings)
        else {
            return
        }
        state.correction -= min(state.correction, settings.fineStep)
        state.lastProbeTick = state.tick
        state.probePending = true
    }

    /// Refaults the round's steps did not lower: they become the baseline and the steps are not kept.
    static func giveBack(_ state: inout BalloonState) {
        state.correction -= min(state.correction, state.budgetAdded)
        state.budgetSteps = 0
        state.budgetAdded = 0
        let sorted = state.refaultHistory.sorted()
        state.refaultBaseline = max(state.refaultBaseline, sorted.isEmpty ? 0 : sorted[sorted.count / 2])
    }
}
