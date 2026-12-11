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
/// guest drop it, so cache cannot ratchet the target up to the full VM. File refaults are
/// ignored (re-reads are cheap on Virtualization.framework). Direct reclaim in the guest
/// (`pgsteal_direct`) means it is short of memory right now: grow at once and hold.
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

    /// The mapped part of the page cache. Agents that do not report `file_mapped`
    /// fall back to half the active file list, which holds most mapped pages.
    static func mappedEstimate(_ sample: BalloonSample) -> UInt64 {
        if sample.fileMapped > 0 {
            return sample.fileMapped
        }
        let active: UInt64
        if sample.activeFile > 0 {
            active = sample.activeFile
        } else {
            active = sample.file > sample.inactiveFile ? sample.file - sample.inactiveFile : 0
        }
        return active / 2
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
    /// Takes at most a quarter of the reclaimable cache per step (at least 64 MiB).
    static func reclaimAmount(_ sample: BalloonSample, _ settings: BalloonSettings) -> UInt64? {
        let reclaimable = sample.file > sample.shmem ? sample.file - sample.shmem : 0
        let keep = allowance(sample, settings)
        guard reclaimable > keep + settings.deadband else {
            return nil
        }
        let amount = roundDownMiB(min(reclaimable - keep, max(64 * mib, reclaimable / 4)))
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
        let wanted = target(sample, settings)

        if let burst = burst(sample: sample, wanted: wanted, state: &next, settings: settings) {
            return (burst, next)
        }
        if next.hold > 0 {
            next.hold -= 1
        }
        if wanted > next.current {
            next.lowerSince = 0
            return (BalloonDecision(target: wanted, reason: .grow), next)
        }
        if next.hold > 0 {
            next.lowerSince = 0
            return (BalloonDecision(reason: .hold), next)
        }
        if next.current - wanted > settings.deadband {
            next.lowerSince += 1
            guard next.lowerSince >= settings.shrinkTicks else {
                return (.none, next)
            }
            next.lowerSince = 0
            var shrinkTo = wanted
            if settings.shrinkStep > 0, next.current - wanted > settings.shrinkStep {
                shrinkTo = next.current - settings.shrinkStep
            }
            let decision = BalloonDecision(
                reclaimBytes: reclaimAmount(sample, settings),
                compact: true,
                target: shrinkTo,
                reason: .shrink
            )
            return (decision, next)
        }
        next.lowerSince = 0
        if settings.reclaimEveryTicks > 0, next.tick % settings.reclaimEveryTicks == 0,
            let amount = reclaimAmount(sample, settings)
        {
            return (BalloonDecision(reclaimBytes: amount, reason: .trim), next)
        }
        return (.none, next)
    }

    /// Direct reclaim since the last tick above the threshold: grow by `burstGrow` and hold.
    private static func burst(
        sample: BalloonSample,
        wanted: UInt64,
        state: inout BalloonState,
        settings: BalloonSettings
    ) -> BalloonDecision? {
        let previous = state.lastPgstealDirect
        state.lastPgstealDirect = sample.pgstealDirect
        guard let previous, sample.pgstealDirect > previous,
            sample.pgstealDirect - previous > settings.directStealPages
        else {
            return nil
        }
        let grown = min(settings.vmSize, roundUpMiB(max(wanted, state.current + settings.burstGrow)))
        state.hold = settings.holdTicks
        state.lowerSince = 0
        return BalloonDecision(target: grown > state.current ? grown : nil, reason: .burst)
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
