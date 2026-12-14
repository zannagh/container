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

import Testing

@testable import ContainerRuntimeLinuxServer

struct BalloonCorrectionTests {
    let mib = BalloonPolicyTests.mib
    let page: UInt64 = 4096

    /// A service VM at its 940 MiB target, with the trims off so only pressure moves it.
    func settled() -> (BalloonSettings, BalloonState) {
        var settings = BalloonPolicyTests.service()
        settings.reclaimEveryTicks = 0
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        state.lastPgstealDirect = 0
        return (settings, state)
    }

    /// Runs one tick per cumulative steal reading, applying targets, and returns the decisions.
    func feed(_ steals: [UInt64], state: inout BalloonState, settings: BalloonSettings) -> [BalloonDecision] {
        steals.map { (steal: UInt64) -> BalloonDecision in
            let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 1200 * mib, mapped: 40 * mib, steal: steal)
            let (decision, next) = BalloonPolicy.step(sample: s, state: state, settings: settings)
            state = next
            if let target = decision.target {
                state = BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
            }
            return decision
        }
    }

    /// `ticks` readings that each add `pages`, after `base`.
    func rising(_ pages: UInt64, ticks: Int, after base: UInt64) -> [UInt64] {
        (1...ticks).map { base + UInt64($0) * pages }
    }

    @Test func quietAfterADeflateClosesTheEpisodeAndLearnsTheCorrection() {
        let (settings, start) = settled()
        var state = start
        let burst = feed(rising(3000, ticks: 3, after: 0), state: &state, settings: settings)
        #expect(burst.last?.reason == .burst)
        #expect(state.current == 1068 * mib)
        #expect(state.episodeOpen)
        _ = feed(Array(repeating: 9000, count: settings.verifyTicks), state: &state, settings: settings)
        #expect(!state.episodeOpen)
        #expect(state.deflateStreak == 0)
        #expect(state.correction == 128 * mib)
        #expect(BalloonCorrection.corrected(940 * mib, state, settings) == 1068 * mib)
    }

    @Test func aDeflateWhileStillShrinkingLearnsOnlyWhatItAdded() {
        let (settings, start) = settled()
        var state = start
        // Still 1060 MiB above the 940 MiB target, on the way down.
        state.current = 2000 * mib
        state.hold = 100
        _ = feed(rising(3000, ticks: 3, after: 0), state: &state, settings: settings)
        #expect(state.current == 2128 * mib)
        _ = feed(Array(repeating: 9000, count: settings.verifyTicks), state: &state, settings: settings)
        #expect(!state.episodeOpen)
        #expect(state.correction == 128 * mib)
    }

    @Test func aNewEpisodeStartsANewStreakAndTheHoldDoesNotGrow() {
        let (settings, start) = settled()
        var z3 = start
        var z2 = start
        let z2Settings = BalloonSimulation.z2(settings)
        // Two episodes 40 s apart, within the first hold. The current rules close the first
        // after 30 quiet seconds: the second starts a new streak, and since the guest was quiet
        // at the corrected level it needs `persistTicks` of pressure. z2 counts it into the
        // streak and doubles the hold.
        let first = rising(3000, ticks: 3, after: 0)
        let quiet: [UInt64] = Array(repeating: 9000, count: 20)
        let second = rising(3000, ticks: 10, after: 9000)
        _ = feed(first + quiet + second, state: &z3, settings: settings)
        _ = feed(first + quiet + second, state: &z2, settings: z2Settings)
        #expect(z3.deflateStreak == 1)
        #expect(z3.hold <= settings.holdTicks)
        #expect(z2.deflateStreak >= 2)
        #expect(z2.hold > settings.holdTicks)
    }

    @Test func aDeflateNeverShortensARunningHold() {
        let (settings, start) = settled()
        var state = start
        state.hold = 200
        let decisions = feed(rising(3000, ticks: 3, after: 0), state: &state, settings: settings)
        #expect(decisions.last?.reason == .burst)
        #expect(state.hold == 198)
    }

    @Test func shortBurstsAtAProvenLevelAreNotPressure() {
        let (settings, start) = settled()
        var state = start
        state.correction = 128 * mib
        state.current = 1068 * mib
        // Four ticks of direct reclaim: enough for the window, not for `persistTicks`.
        let short = feed(rising(3000, ticks: 4, after: 0), state: &state, settings: settings)
        #expect(!short.contains { $0.reason == .burst })
        _ = feed(Array(repeating: 12_000, count: 2 * settings.persistTicks), state: &state, settings: settings)
        // Pressure that keeps going is answered once it filled `persistTicks` ticks.
        let long = feed(rising(3000, ticks: settings.persistTicks, after: 12_000), state: &state, settings: settings)
        #expect(long.last?.reason == .burst)
        #expect(long.dropLast().allSatisfy { $0.reason != .burst })
    }

    @Test func theCorrectionHalvesAfterLongQuiet() {
        let (settings, start) = settled()
        var state = start
        state.correction = 512 * mib
        state.current = 1452 * mib
        _ = feed(Array(repeating: 0, count: settings.learnTicks), state: &state, settings: settings)
        #expect(state.correction == 256 * mib)
        _ = feed(Array(repeating: 0, count: settings.learnTicks), state: &state, settings: settings)
        // Never less than `fineStep` at a time.
        #expect(state.correction == 128 * mib)
        _ = feed(Array(repeating: 0, count: settings.learnTicks + settings.shrinkTicks), state: &state, settings: settings)
        #expect(state.correction == 0)
        #expect(state.current == 940 * mib)
    }

    @Test func theCorrectionFollowsUsage() {
        let (settings, start) = settled()
        var state = start
        state.correction = 128 * mib
        state.current = 1068 * mib
        let busier = BalloonPolicyTests.sample(nonCache: 800 * mib, file: 100 * mib)
        let (decision, _) = BalloonPolicy.step(sample: busier, state: state, settings: settings)
        #expect(decision.reason == .grow)
        #expect(decision.target == (800 + 256 + 256 + 128 + 128) * mib)
    }

    @Test func trimsTakeOnlyInactiveCache() {
        let settings = BalloonPolicyTests.node()
        // 1600 MiB of cache, 1500 MiB of it active: at most the inactive 100 MiB goes.
        let hot = BalloonSample(usage: 4 * BalloonPolicyTests.gib, file: 1600 * mib, inactiveFile: 100 * mib, activeFile: 1500 * mib)
        #expect(BalloonPolicy.reclaimAmount(hot, settings) == 100 * mib)
        // Inactive cache within the deadband: nothing to trim.
        let hotter = BalloonSample(usage: 4 * BalloonPolicyTests.gib, file: 1600 * mib, inactiveFile: 40 * mib, activeFile: 1560 * mib)
        #expect(BalloonPolicy.reclaimAmount(hotter, settings) == nil)
        // Agents without the LRU lists keep the old rule.
        let unknown = BalloonSample(usage: 4 * BalloonPolicyTests.gib, file: 1600 * mib, fileMapped: 200 * mib)
        #expect(BalloonPolicy.reclaimAmount(unknown, settings) == 400 * mib)
    }
}
