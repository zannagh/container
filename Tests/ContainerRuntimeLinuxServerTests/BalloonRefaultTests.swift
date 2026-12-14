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

struct BalloonRefaultTests {
    let mib = BalloonPolicyTests.mib

    /// A service VM at its 940 MiB target, with the trims off.
    func settled() -> (BalloonSettings, BalloonState) {
        var settings = BalloonPolicyTests.service()
        settings.reclaimEveryTicks = 0
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        state.lastPgstealDirect = 0
        state.lastRefaultFile = 0
        return (settings, state)
    }

    /// Runs one tick per refault rate (pages per tick), applying targets, and returns the decisions.
    func feed(
        _ rates: [UInt64],
        state: inout BalloonState,
        settings: BalloonSettings,
        nonCache: UInt64 = 300
    ) -> [BalloonDecision] {
        var total = state.lastRefaultFile ?? 0
        return rates.map { (rate: UInt64) -> BalloonDecision in
            total += rate
            var s = BalloonPolicyTests.sample(nonCache: nonCache * mib, file: 1200 * mib, mapped: 40 * mib)
            s.refaultFile = total
            let (decision, next) = BalloonPolicy.step(sample: s, state: state, settings: settings)
            state = next
            if let target = decision.target {
                state = BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
            }
            return decision
        }
    }

    func refaultDeflates(_ decisions: [BalloonDecision]) -> Int {
        decisions.filter { $0.reason == .refault }.count
    }

    @Test func sustainedRefaultsDeflateWithoutDirectReclaim() {
        let (settings, start) = settled()
        var state = start
        // 10 000 pages (39 MiB) per tick, no direct reclaim at all: the z3 thrash.
        let decisions = feed(Array(repeating: 10_000, count: 3), state: &state, settings: settings)
        #expect(decisions.last?.reason == .refault)
        // Twice the 30 000 pages refaulted in the window.
        #expect(state.current == BalloonPolicy.roundUpMiB(940 * mib + 2 * 30_000 * BalloonPressure.pageSize))
        #expect(state.episodeOpen)
        #expect(state.refaultDeflates == 1)
        var z3 = start
        let none = feed(Array(repeating: 10_000, count: 30), state: &z3, settings: BalloonSimulation.z3(settings))
        #expect(none.allSatisfy { $0.reason != .refault && $0.reason != .burst })
    }

    @Test func refaultsBelowThePressureLevelStopShrinksUntilQuiet() {
        let (settings, start) = settled()
        var state = start
        state.current = 1500 * mib
        // 2000 pages (8 MiB) per tick: above the quiet level, below pressure.
        let running = feed(Array(repeating: 2000, count: 100), state: &state, settings: settings)
        #expect(running.allSatisfy { $0.reason == .hold })
        #expect(state.current == 1500 * mib)
        let quiet = feed(Array(repeating: 0, count: settings.refaultQuietTicks + settings.shrinkTicks), state: &state, settings: settings)
        #expect(quiet.contains { $0.reason == .shrink })
        #expect(state.current == 940 * mib)
    }

    @Test func refaultsHoldTheProbeBack() {
        var (settings, start) = settled()
        // Steady refaults would settle into the baseline after 5 minutes; keep them running here.
        settings.refaultSettleTicks = 0
        var state = start
        state.correction = 512 * mib
        state.current = 1452 * mib
        _ = feed(Array(repeating: 2000, count: settings.learnTicks + 10), state: &state, settings: settings)
        #expect(state.correction == 512 * mib)
        _ = feed(Array(repeating: 0, count: settings.refaultQuietTicks), state: &state, settings: settings)
        #expect(state.correction == 256 * mib)
        #expect(state.probePending)
    }

    @Test func refaultsThatMoreRoomDoesNotStopBecomeTheBaseline() {
        let (settings, start) = settled()
        var state = start
        // A pod re-reading its files at its own limit: 20 000 pages per tick, whatever the balloon does.
        let decisions = feed(Array(repeating: 20_000, count: 300), state: &state, settings: settings)
        #expect(refaultDeflates(decisions) == settings.maxRefaultDeflates)
        #expect(state.refaultBaseline == 20_000)
        #expect(state.current <= 940 * mib + UInt64(settings.maxRefaultDeflates) * settings.burstGrow)
        // What those deflates added did not help and is not learned: the VM shrinks back.
        _ = feed(Array(repeating: 20_000, count: 300), state: &state, settings: settings)
        #expect(state.correction == 0)
        #expect(state.current == 940 * mib)
        // Once it stops the baseline goes.
        _ = feed(Array(repeating: 0, count: settings.refaultQuietTicks), state: &state, settings: settings)
        #expect(state.refaultBaseline == 0)
    }

    @Test func refaultsThatFallAfterTheDeflatesAreStillAnswered() {
        let (settings, start) = settled()
        var state = start
        // The guest is far below its working set: each deflate brings the refaults down, so
        // the controller keeps answering past `maxRefaultDeflates`.
        var rate: UInt64 = 60_000
        var decisions: [BalloonDecision] = []
        for _ in 0..<60 {
            let decision = feed([rate], state: &state, settings: settings)
            decisions += decision
            if decision.last?.reason == .refault {
                rate = rate * 2 / 3
            }
        }
        #expect(refaultDeflates(decisions) > settings.maxRefaultDeflates)
        #expect(state.refaultBaseline == 0)
    }

    @Test func refaultsAfterAShrinkAreTheControllersOwnOnce() {
        let (settings, start) = settled()
        var state = start
        state.current = 1500 * mib
        // The shrink to 940 MiB drops 560 MiB (143 360 pages): at most a tenth of it a tick
        // is the controller's own.
        let shrink = feed(Array(repeating: 0, count: settings.shrinkTicks), state: &state, settings: settings)
        #expect(shrink.last?.reason == .shrink)
        #expect(state.ownRefaultPerTick == 14_336)
        // The guest reads 10 000 pages a tick of it back: no pressure, but no further shrink either.
        let after = feed(Array(repeating: 10_000, count: 5), state: &state, settings: settings)
        #expect(after.allSatisfy { $0.reason == .hold })
        #expect(BalloonRefault.running(state, settings))
        // Reading 50 000 pages a tick is beyond what the shrink can explain.
        let thrash = feed(Array(repeating: 50_000, count: 3), state: &state, settings: settings)
        #expect(thrash.last?.reason == .refault)
    }

    @Test func aLoopOverASetThatDoesNotFitIsAnsweredUntilItFits() {
        let (settings, start) = settled()
        var state = start
        // 1100 MiB short and refaulting all of it every tick until the whole set fits: two
        // deflates (1 GiB) do not lower the rate at all, yet the third makes it fit.
        var decisions: [BalloonDecision] = []
        for _ in 0..<60 {
            let short = state.current >= 2040 * mib ? 0 : UInt64(1100 * 256)
            decisions += feed([short], state: &state, settings: settings)
        }
        #expect(refaultDeflates(decisions) == 3)
        #expect(state.current == settings.vmSize)
        #expect(state.refaultBaseline == 0)
    }

    @Test func refaultsThatRunWithoutPressureSettleIntoTheBaseline() {
        let (settings, start) = settled()
        var state = start
        state.current = 1500 * mib
        let decisions = feed(Array(repeating: 2000, count: settings.refaultSettleTicks + settings.refaultQuietTicks + 10), state: &state, settings: settings)
        #expect(state.refaultBaseline == 2000)
        #expect(decisions.contains { $0.reason == .shrink })
        #expect(state.current == 940 * mib)
    }

    @Test func aProbeADeflateAnswersBacksTheNextOneOff() {
        let (settings, start) = settled()
        var state = start
        state.correction = 512 * mib
        state.current = 1452 * mib
        _ = feed(Array(repeating: 0, count: settings.learnTicks), state: &state, settings: settings)
        #expect(state.correction == 256 * mib)
        // The probe was too low: the guest refaults until a deflate answers it.
        _ = feed(Array(repeating: 10_000, count: 2 * settings.persistTicks), state: &state, settings: settings)
        #expect(state.probeFailures == 1)
        #expect(BalloonCorrection.probeInterval(state, settings) == 2 * settings.learnTicks)
        #expect(!state.probePending)
    }

    @Test func probeBackoffIsCapped() {
        let settings = BalloonPolicyTests.node()
        var state = BalloonState(vmSize: settings.vmSize)
        state.probeFailures = 10
        #expect(BalloonCorrection.probeInterval(state, settings) == settings.learnTicks << settings.maxProbeBackoff)
    }

    @Test func theTargetNeverGoesBelowTheActiveFileList() {
        let settings = BalloonPolicyTests.node()
        // 5 GiB not cache, 3 GiB cache of which 2.5 GiB active (inactive reported only).
        let s = BalloonSample(usage: 8 * BalloonPolicyTests.gib, file: 3 * BalloonPolicyTests.gib, inactiveFile: 512 * mib)
        #expect(BalloonPolicy.activeEstimate(s) == 2560 * mib)
        #expect(BalloonPolicy.workingSetFloor(s, settings) == (5120 + 2560 + 128 + 128) * mib)
        #expect(BalloonPolicy.target(s, settings) < BalloonPolicy.workingSetFloor(s, settings))
        let (decision, _) = BalloonPolicy.step(sample: s, state: BalloonState(vmSize: settings.vmSize), settings: settings)
        #expect(decision.target == nil)
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 7 * BalloonPolicyTests.gib
        let (grow, _) = BalloonPolicy.step(sample: s, state: state, settings: settings)
        #expect(grow.reason == .grow)
        #expect(grow.target == BalloonPolicy.workingSetFloor(s, settings))
        // Agents without the LRU lists, or the floor turned off: no floor.
        let unknown = BalloonSample(usage: 8 * BalloonPolicyTests.gib, file: 3 * BalloonPolicyTests.gib)
        #expect(BalloonPolicy.workingSetFloor(unknown, settings) == 0)
        #expect(BalloonPolicy.workingSetFloor(s, BalloonSimulation.z3(settings)) == 0)
        // Services keep their small headroom: no floor.
        #expect(BalloonPolicy.workingSetFloor(s, BalloonPolicyTests.service()) == 0)
    }
}
