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

/// Sizing rules of the memory balloon controller, free of I/O so they can be unit tested.
///
/// Target = memory the guest cannot drop (everything but page cache, plus shmem)
///        + a page cache allowance (the mapped part of the cache, clamped)
///        + headroom + guest kernel overhead,
/// clamped between the class floor and the VM size.
///
/// Page cache above the allowance is left out on purpose: shrinking the balloon makes the
/// guest drop it, so cache cannot ratchet the target up to the full VM. The active file list
/// is the exception: the target never goes below it (`workingSetFloor`), since the guest
/// would only read it again. Sustained direct reclaim or file refaults in the guest beyond
/// what the controller caused itself mean it is short of memory: deflate in proportion and
/// hold (see `BalloonPressure`, `BalloonRefault`). What the guest then needs above the target
/// is learned and added to later targets (see `BalloonCorrection`).
enum BalloonPolicy {
    static let mib: UInt64 = 1 << 20

    static func roundUpMiB(_ bytes: UInt64) -> UInt64 {
        (bytes + mib - 1) / mib * mib
    }

    static func roundDownMiB(_ bytes: UInt64) -> UInt64 {
        bytes / mib * mib
    }

    /// Memory the guest cannot give up without swap: anon, kernel, sockets and shmem.
    static func floor(_ sample: BalloonSample) -> UInt64 {
        let nonCache = sample.usage > sample.file ? sample.usage - sample.file : 0
        return nonCache + min(sample.shmem, sample.file)
    }

    /// The active file list; agents that report only `inactive_file` give it as the rest of the cache.
    static func activeEstimate(_ sample: BalloonSample) -> UInt64 {
        if sample.activeFile > 0 {
            return sample.activeFile
        }
        return sample.file > sample.inactiveFile ? sample.file - sample.inactiveFile : 0
    }

    /// The mapped part of the page cache. Agents that do not report `file_mapped`
    /// fall back to half the active file list, which holds most mapped pages.
    static func mappedEstimate(_ sample: BalloonSample) -> UInt64 {
        if sample.fileMapped > 0 {
            return sample.fileMapped
        }
        return activeEstimate(sample) / 2
    }

    /// The least the target may be: memory that is not cache, the active file list, kernel
    /// overhead and `workingSetMargin`. 0 when the margin is off or the agent reports no LRU list.
    static func workingSetFloor(_ sample: BalloonSample, _ settings: BalloonSettings) -> UInt64 {
        guard let margin = settings.workingSetMargin, sample.activeFile > 0 || sample.inactiveFile > 0 else {
            return 0
        }
        let wanted = floor(sample) + activeEstimate(sample) + settings.guestOverhead + margin
        return min(settings.vmSize, roundUpMiB(wanted))
    }

    /// Page cache the target leaves room for: `clamp(mapped, cacheKeep, maxCache)`.
    static func allowance(_ sample: BalloonSample, _ settings: BalloonSettings) -> UInt64 {
        let upper = max(settings.maxCache, settings.cacheKeep)
        return min(upper, max(settings.cacheKeep, mappedEstimate(sample)))
    }

    /// The balloon target for one sample, rounded up to 1 MiB.
    static func target(_ sample: BalloonSample, _ settings: BalloonSettings) -> UInt64 {
        let wanted = floor(sample) + allowance(sample, settings) + settings.headroom + settings.guestOverhead
        return min(settings.vmSize, max(settings.floor, roundUpMiB(wanted)))
    }

    /// Bytes of page cache to ask the guest to reclaim, or nil when the cache already fits.
    /// Takes at most a quarter of the reclaimable cache per step (at least 64 MiB), and when
    /// the agent reports the LRU lists, no more than the inactive list: trimming active cache
    /// makes the guest read it again, and that direct reclaim would pass as the controller's own.
    static func reclaimAmount(_ sample: BalloonSample, _ settings: BalloonSettings) -> UInt64? {
        let reclaimable = sample.file > sample.shmem ? sample.file - sample.shmem : 0
        let keep = allowance(sample, settings)
        guard reclaimable > keep + settings.deadband else {
            return nil
        }
        var excess = reclaimable - keep
        if sample.activeFile > 0 || sample.inactiveFile > 0 {
            excess = min(excess, sample.inactiveFile)
            guard excess > settings.deadband else {
                return nil
            }
        }
        let amount = roundDownMiB(min(excess, max(64 * mib, reclaimable / 4)))
        return amount > 0 ? amount : nil
    }

    /// One controller tick: what to do for this sample, and the state after it.
    ///
    /// `state.current` changes only through `applied(_:ok:to:)`, once the VM accepted a target.
    static func step(
        sample: BalloonSample,
        state: BalloonState,
        settings: BalloonSettings
    ) -> (BalloonDecision, BalloonState) {
        var next = state
        guard !next.disabled else {
            return (.none, next)
        }
        next.tick += 1
        let computed = max(target(sample, settings), workingSetFloor(sample, settings))
        BalloonBudget.record(floor(sample), &next, settings)
        BalloonPressure.observe(sample, &next, settings)
        BalloonCorrection.update(wanted: computed, state: &next, settings: settings)
        let wanted = BalloonCorrection.corrected(computed, next, settings)
        let decision = decide(sample: sample, wanted: wanted, state: &next, settings: settings)
        BalloonPressure.charge(decision, &next, settings)
        return (decision, next)
    }

    private static func decide(
        sample: BalloonSample,
        wanted: UInt64,
        state: inout BalloonState,
        settings: BalloonSettings
    ) -> BalloonDecision {
        if BalloonPressure.sustained(state, settings) {
            if BalloonRefault.answer(&state, settings) {
                return BalloonPressure.deflate(wanted: wanted, state: &state, settings: settings)
            }
        }
        if state.hold > 0 {
            state.hold -= 1
        }
        if wanted > state.current {
            state.lowerSince = 0
            if BalloonPressure.pressureTicks(in: BalloonPressure.window(settings), state, settings) > 0 {
                // Growth that answers pressure counts like a deflate for the probe clock.
                state.lastProbeTick = state.tick
            }
            return BalloonDecision(target: wanted, reason: .grow)
        }
        if let step = BalloonBudget.grow(wanted: wanted, state: &state, settings: settings) {
            state.lowerSince = 0
            state.lastResizeTick = state.tick
            return step
        }
        if state.hold > 0 || BalloonRefault.running(state, settings) {
            if state.hold == 0, BalloonBudget.enabled(settings) {
                BalloonBudget.settle(wanted: wanted, state: &state, settings: settings)
            }
            state.lowerSince = 0
            return BalloonDecision(reason: .hold)
        }
        if let shrink = shrink(sample: sample, wanted: wanted, state: &state, settings: settings) {
            return shrink
        }
        if settings.reclaimEveryTicks > 0, state.tick % settings.reclaimEveryTicks == 0,
            let amount = reclaimAmount(sample, settings)
        {
            return BalloonDecision(reclaimBytes: amount, reason: .trim)
        }
        return .none
    }

    /// The shrink once a lower target held for `shrinkTicks`, `.none` while it waits, or nil
    /// when there is nothing to shrink. Capped steps halve the distance near the goal, at least `fineStep`.
    private static func shrink(
        sample: BalloonSample,
        wanted goal: UInt64,
        state: inout BalloonState,
        settings: BalloonSettings
    ) -> BalloonDecision? {
        guard state.current > goal, state.current - goal > settings.deadband else {
            state.lowerSince = 0
            return nil
        }
        state.lowerSince += 1
        guard state.lowerSince >= settings.shrinkTicks else {
            return BalloonDecision.none
        }
        // With a budget each step waits a full refault window, so the level shows what it cost.
        if BalloonBudget.enabled(settings), state.tick - state.lastResizeTick < settings.refaultQuietTicks {
            return BalloonDecision.none
        }
        state.lowerSince = 0
        state.lastResizeTick = state.tick
        state.lastShrinkTick = state.tick
        var steps = settings
        if BalloonBudget.enabled(settings), settings.budgetStep > 0 {
            steps.shrinkStep = min(settings.shrinkStep == 0 ? settings.budgetStep : settings.shrinkStep, settings.budgetStep)
        }
        let shrinkTo = state.current - shrinkStep(gap: state.current - goal, steps)
        return BalloonDecision(
            reclaimBytes: reclaimAmount(sample, settings),
            compact: true,
            target: shrinkTo,
            reason: .shrink
        )
    }

    /// How far one shrink goes for a distance `gap` above the goal.
    static func shrinkStep(gap: UInt64, _ settings: BalloonSettings) -> UInt64 {
        guard settings.shrinkStep > 0 else {
            return gap
        }
        let step = min(settings.shrinkStep, max(settings.fineStep, roundDownMiB(gap / 2)))
        if step >= gap || gap - step <= settings.deadband {
            return gap
        }
        return step
    }

    /// Records whether the VM accepted `target`. After `maxFailures` failures in a row the
    /// controller turns itself off.
    static func applied(_ target: UInt64, ok: Bool, to state: BalloonState, settings: BalloonSettings) -> BalloonState {
        var next = state
        if ok {
            next.current = target
            next.failures = 0
        } else {
            next.failures += 1
            if next.failures >= settings.maxFailures {
                next.disabled = true
            }
        }
        return next
    }
}
