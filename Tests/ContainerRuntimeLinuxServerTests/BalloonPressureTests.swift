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

struct BalloonPressureTests {
    let mib = BalloonPolicyTests.mib
    let gib = BalloonPolicyTests.gib
    let page: UInt64 = 4096

    func sample(steal: UInt64) -> BalloonSample {
        BalloonPolicyTests.sample(nonCache: 300 * mib, file: 1200 * mib, mapped: 40 * mib, steal: steal)
    }

    /// Runs one tick per steal reading and returns the decisions.
    func feed(_ steals: [UInt64], state: inout BalloonState, settings: BalloonSettings) -> [BalloonDecision] {
        steals.map { (steal: UInt64) -> BalloonDecision in
            let (decision, next) = BalloonPolicy.step(sample: sample(steal: steal), state: state, settings: settings)
            state = next
            if let target = decision.target {
                state = BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
            }
            return decision
        }
    }

    @Test func ownReclaimIsNotPressure() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.lastPgstealDirect = 0
        // Tick 3 shrinks and reclaims 300 MiB; the guest reports all of it as direct reclaim
        // on the next three ticks.
        let reclaimed = 300 * mib / page
        let decisions = feed([0, 0, 0, reclaimed / 3, 2 * reclaimed / 3, reclaimed], state: &state, settings: settings)
        #expect(decisions[2].reason == .shrink)
        #expect(decisions[2].reclaimBytes == 300 * mib)
        #expect(!decisions.contains { $0.reason == .burst })
        #expect(state.hold == 0)
        #expect(state.current == 940 * mib)
    }

    @Test func shrinkInflationIsNotPressure() {
        let settings = BalloonPolicyTests.node()
        var state = BalloonState(vmSize: settings.vmSize)
        state.lastPgstealDirect = 0
        // A 512 MiB shrink step plus its reclaim; the balloon driver steals the step over four ticks.
        let s = BalloonPolicyTests.sample(nonCache: 3 * gib, file: 2 * gib, mapped: 300 * mib)
        var steal: UInt64 = 0
        var decisions: [BalloonDecision] = []
        for tick in 0..<8 {
            let (decision, next) = BalloonPolicy.step(sample: withSteal(s, steal), state: state, settings: settings)
            state = next
            if let target = decision.target {
                state = BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
            }
            decisions.append(decision)
            if tick == 2 {
                steal += (decision.reclaimBytes ?? 0) / page
            }
            if tick >= 2 && tick < 6 {
                steal += 128 * mib / page
            }
        }
        #expect(decisions[2].reason == .shrink)
        #expect(!decisions.contains { $0.reason == .burst })
    }

    @Test func ownChargeExpiresAfterTheSettleWindow() {
        var settings = BalloonPolicyTests.service()
        settings.reclaimEveryTicks = 0
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        state.lastPgstealDirect = 0
        BalloonPressure.charge(BalloonDecision(reclaimBytes: gib, reason: .trim), &state, settings)
        #expect(state.settleLeft == settings.settleTicks)
        // Quiet for the whole window: the charge is dropped, and later stalls count in full.
        _ = feed(Array(repeating: 0, count: settings.settleTicks), state: &state, settings: settings)
        #expect(state.ownSteal == 0)
        let decisions = feed([3000, 6000, 9000], state: &state, settings: settings)
        #expect(decisions.last?.reason == .burst)
    }

    @Test func deflateIsProportionalAndCapped() {
        let settings = BalloonPolicyTests.node()
        // About 35 MiB stolen in the window: twice that is below the smallest step.
        var small = BalloonState(vmSize: settings.vmSize)
        small.current = 6 * gib
        small.lastPgstealDirect = 0
        let a = feed([3000, 6000, 9000], state: &small, settings: settings)
        #expect(a.last?.target == 6 * gib + settings.minGrow)
        // 150 MiB stolen: 300 MiB.
        var mid = BalloonState(vmSize: settings.vmSize)
        mid.current = 6 * gib
        mid.lastPgstealDirect = 0
        let step = 50 * mib / page
        let b = feed([step, 2 * step, 3 * step], state: &mid, settings: settings)
        #expect(b.last?.target == 6 * gib + 300 * mib)
        // 1.2 GiB stolen: capped at 512 MiB.
        var large = BalloonState(vmSize: settings.vmSize)
        large.current = 6 * gib
        large.lastPgstealDirect = 0
        let c = feed([100_000, 200_000, 300_000], state: &large, settings: settings)
        #expect(c.last?.target == 6 * gib + settings.burstGrow)
    }

    @Test func deflatesAreSpacedAndPressureMustBeSustained() {
        let settings = BalloonPolicyTests.node()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 6 * gib
        state.lastPgstealDirect = 0
        // Pressure on every tick for 20 ticks.
        let steals = (1...20).map { UInt64($0) * 5000 }
        let decisions = feed(steals, state: &state, settings: settings)
        let bursts = decisions.enumerated().filter { $0.element.reason == .burst }.map { $0.offset }
        // The first after three ticks; each later one needs a fresh window and the gap.
        #expect(bursts.first == 2)
        #expect(zip(bursts, bursts.dropFirst()).allSatisfy { $1 - $0 >= max(settings.deflateGapTicks, settings.pressureTicks) })
        #expect(bursts.count <= 4)

        // Isolated ticks of direct reclaim never deflate.
        var isolated = BalloonState(vmSize: settings.vmSize)
        isolated.current = 6 * gib
        isolated.lastPgstealDirect = 0
        let spikes = feed([5000, 5000, 5000, 10_000, 10_000, 10_000, 15_000], state: &isolated, settings: settings)
        #expect(!spikes.contains { $0.reason == .burst })
    }

    @Test func holdDoublesWithinAStreak() {
        let settings = BalloonPolicyTests.node()
        #expect(BalloonPressure.holdTicks(streak: 1, settings) == 30)
        #expect(BalloonPressure.holdTicks(streak: 2, settings) == 60)
        #expect(BalloonPressure.holdTicks(streak: 4, settings) == 240)
        #expect(BalloonPressure.holdTicks(streak: 9, settings) == settings.maxHoldTicks)
    }

    @Test func shrinkStepsGetSmallerNearTheGoal() {
        let settings = BalloonPolicyTests.node()
        #expect(BalloonPolicy.shrinkStep(gap: 2 * gib, settings) == 512 * mib)
        #expect(BalloonPolicy.shrinkStep(gap: 724 * mib, settings) == 362 * mib)
        #expect(BalloonPolicy.shrinkStep(gap: 362 * mib, settings) == 181 * mib)
        // What would be left after the smallest step is within the deadband: go all the way.
        #expect(BalloonPolicy.shrinkStep(gap: 181 * mib, settings) == 181 * mib)
        #expect(BalloonPolicy.shrinkStep(gap: 100 * mib, settings) == 100 * mib)
        // Uncapped classes go to the goal at once.
        #expect(BalloonPolicy.shrinkStep(gap: 2 * gib, BalloonPolicyTests.service()) == 2 * gib)
    }

    private func withSteal(_ s: BalloonSample, _ steal: UInt64) -> BalloonSample {
        var s = s
        s.pgstealDirect = steal
        return s
    }
}
