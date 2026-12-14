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

/// What the guest needs above the computed target, learned from pressure.
///
/// The target formula cannot see all of the guest's idle working set: kernel memory outside
/// the container cgroup, and shmem when the guest agent reports none. When the target sits
/// below that working set the guest reclaims at idle, and answering each reclaim with a
/// deflate (and a longer hold, which stops trims and lets the cache fill the new room)
/// ratchets the balloon up to the full VM.
///
/// So a pressure deflate opens an episode. Once the guest stays quiet for `verifyTicks`,
/// the episode closes: the streak ends, and what the VM then holds above the computed
/// target becomes the correction, added to every later target. It grows by at most what
/// the episode's deflates added, so a deflate while the balloon is still shrinking toward
/// its first target does not turn the rest of that gap into a correction. Pressure at the
/// proven level must persist for `persistTicks` before the next deflate. Every `learnTicks`
/// after the last deflate the correction is halved (at least by `fineStep`), a probe whether
/// the guest still needs it: short pressure that is not answered does not stop the probes,
/// so recurring bursts cannot ratchet it up. Falling usage lowers the target through the
/// formula itself.
///
/// A probe waits while refaults run (see `BalloonRefault`): halving the correction under a
/// guest that already re-reads its cache only deepens the thrash. A probe that a deflate
/// answers within `learnTicks` was too low: each such probe in a row doubles the time to the
/// next one, up to `maxProbeBackoff` times; a probe that holds resets it.
enum BalloonCorrection {
    /// The computed target plus the correction, at most the VM size.
    static func corrected(_ wanted: UInt64, _ state: BalloonState, _ settings: BalloonSettings) -> UInt64 {
        min(settings.vmSize, wanted + state.correction)
    }

    /// True when a correction was learned and no episode is open: the guest was quiet here.
    static func proven(_ state: BalloonState) -> Bool {
        !state.episodeOpen && state.correction > 0
    }

    /// Closes the episode after `verifyTicks` quiet ticks, or probes the correction down
    /// `learnTicks` (backed off) after the last deflate or probe once refaults are quiet.
    /// Call once per tick, after `BalloonPressure.observe`.
    static func update(wanted: UInt64, state: inout BalloonState, settings: BalloonSettings) {
        if state.episodeOpen {
            guard settings.verifyTicks > 0, state.sincePressure >= settings.verifyTicks else {
                return
            }
            state.episodeOpen = false
            state.deflateStreak = 0
            let above = state.current > wanted ? state.current - wanted : 0
            state.correction = min(above, state.correction + state.episodeAdded)
            state.episodeAdded = 0
            return
        }
        if BalloonBudget.enabled(settings) {
            BalloonBudget.probe(&state, settings)
            return
        }
        let since = state.tick - max(state.lastDeflateTick ?? 0, state.lastProbeTick ?? 0)
        guard state.correction > 0, settings.learnTicks > 0, since >= probeInterval(state, settings),
            !BalloonRefault.running(state, settings)
        else {
            return
        }
        if state.probePending {
            state.probeFailures = 0
        }
        let half = BalloonPolicy.roundDownMiB(state.correction / 2)
        state.correction -= min(state.correction, max(settings.fineStep, half))
        state.lastProbeTick = state.tick
        state.probePending = true
    }

    /// `learnTicks`, doubled once per probe in a row that a deflate answered.
    static func probeInterval(_ state: BalloonState, _ settings: BalloonSettings) -> Int {
        settings.learnTicks << min(max(0, state.probeFailures), max(0, settings.maxProbeBackoff), 16)
    }

    /// Call on every pressure deflate: one within `learnTicks` of the last probe answers it;
    /// a later one means the probe held.
    static func probeAnswered(_ state: inout BalloonState, _ settings: BalloonSettings) {
        guard state.probePending, let probe = state.lastProbeTick else {
            return
        }
        state.probePending = false
        if state.tick - probe <= settings.learnTicks {
            state.probeFailures = min(state.probeFailures + 1, max(0, settings.maxProbeBackoff))
        } else {
            state.probeFailures = 0
        }
    }
}
