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

/// Release 2 (z2) stopped the oscillation of release 1 (z1) but ratchets up on a busy idle
/// node whose target sits a little below its idle working set: each deflate starts a longer
/// hold, the hold stops the trims, the page cache fills the new room, the next allocation
/// takes it back by direct reclaim, and that deflates again. The streak never ends because
/// a deflate comes every minute. The current rules learn a correction instead.
struct BalloonRatchetTests {
    let mib = BalloonScenarios.mib
    let vmSize = BalloonScenarios.vmSize

    func run(_ settings: BalloonSettings, kernel: UInt64, ticks: Int, before: @escaping (Int, inout SimulatedGuest) -> Void) -> BalloonSimulation {
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: kernel), settings: settings)
        sim.run(ticks: ticks, before: before)
        return sim
    }

    @Test func idleSpikesOnATargetThatRunsShort() {
        // 30 minutes; every minute a job allocates 192 MiB for half a minute.
        let spikes = BalloonScenarios.spikes(spike: 192, period: 30)
        let z1 = run(BalloonSimulation.z1(BalloonPolicyTests.node()), kernel: 450, ticks: 900, before: spikes)
        #expect(z1.returnsToFull >= 10)

        let z2 = run(BalloonSimulation.z2(BalloonPolicyTests.node()), kernel: 450, ticks: 900, before: spikes)
        #expect(z2.deflateCount() >= 15)
        #expect(z2.state.deflateStreak >= 15)
        #expect(BalloonScenarios.shrinks(z2, in: 450..<900) == 0)
        #expect(z2.state.current == vmSize)

        let z3 = run(BalloonPolicyTests.node(), kernel: 450, ticks: 900, before: spikes)
        #expect(z3.deflateCount() <= 2)
        #expect(z3.deflateCount(from: 450) == 0)
        #expect(z3.thrashCount(from: 450) == 0)
        #expect(z3.returnsToFull == 0)
        #expect(z3.state.deflateStreak == 0)
        #expect(z3.state.correction > 0)
        #expect(z3.state.current < 8700 * mib)
    }

    @Test func reclaimBurstsNoSizeRemoves() {
        // 5 minutes to settle, then 20 minutes with a burst of 160 MiB direct reclaim every minute.
        let bursts = BalloonScenarios.reclaimBursts(perTick: 40, period: 30, start: 150)
        let z1 = run(BalloonSimulation.z1(BalloonPolicyTests.node()), kernel: 450, ticks: 750, before: bursts)
        #expect(z1.returnsToFull >= 3)

        let z2 = run(BalloonSimulation.z2(BalloonPolicyTests.node()), kernel: 450, ticks: 750, before: bursts)
        #expect(z2.deflateCount() >= 15)
        #expect(z2.state.current == vmSize)

        let z3 = run(BalloonPolicyTests.node(), kernel: 450, ticks: 750, before: bursts)
        #expect(z3.deflateCount() <= 1)
        #expect(z3.thrashCount(from: 150) == 0)
        #expect(z3.state.current < 8500 * mib)
    }

    @Test func longReclaimBurstsNoSizeRemovesStayBounded() {
        // Four hours; every 20 minutes 12 ticks of 40 MiB direct reclaim, long enough to be
        // answered at a proven level. The probes keep the correction from ratcheting up.
        let bursts = { (tick: Int, guest: inout SimulatedGuest) in
            if tick >= 150 && tick % 600 < 12 {
                guest.steal += 40 * BalloonScenarios.mib / SimulatedGuest.page
            }
        }
        let z3 = run(BalloonPolicyTests.node(), kernel: 450, ticks: 7200, before: bursts)
        // Probes a deflate answers back off, so there are fewer of them than bursts.
        #expect(z3.deflateCount() >= 3)
        #expect(z3.returnsToFull == 0)
        #expect(z3.targets[3600...].allSatisfy { $0 < 9 * BalloonScenarios.gib })
        #expect(z3.state.correction <= 512 * mib)
    }

    @Test func realDemandAfterACorrectionIsAnswered() {
        let settings = BalloonPolicyTests.node()
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 600), settings: settings)
        sim.run(ticks: 600)
        #expect(sim.state.correction > 0)
        #expect(!sim.state.episodeOpen)
        // The hot cache grows by 1000 MiB and stays: pressure that persists is answered.
        sim.run(ticks: 600) { (tick: Int, guest: inout SimulatedGuest) in
            if tick == 600 {
                guest.hot += 1000 * mib
            }
        }
        // Answered within 15 ticks: by a deflate, or by the working set floor as the active
        // file list grows.
        let needed: UInt64 = (600 + 6400 + 2300 + 64) * mib
        #expect(sim.targets[614] >= needed)
        #expect(sim.thrashCount(from: 600) <= 30)
        // The next probe (30 minutes after the last deflate) costs at most one short episode.
        #expect(sim.thrashCount(in: 900..<1000) <= 20)
        #expect(sim.thrashCount(from: 1000) == 0)
        #expect(sim.state.current >= needed)
        #expect(sim.returnsToFull == 0)
    }

    @Test func theCorrectionIsProbedDownWhenQuiet() {
        // Two hours idle. Every 30 quiet minutes the correction is halved; when that turns
        // out too low, one deflate brings it back.
        let z2 = run(BalloonSimulation.z2(BalloonPolicyTests.node()), kernel: 600, ticks: 3600) { _, _ in }
        #expect(z2.deflateCount() >= 10)

        let z3 = run(BalloonPolicyTests.node(), kernel: 600, ticks: 3600) { _, _ in }
        #expect(z3.deflateCount() <= 3)
        #expect(z3.thrashCount(from: 900) <= 20)
        #expect(z3.returnsToFull == 0)
        #expect(z3.targets[900...].allSatisfy { $0 < 9 * BalloonScenarios.gib })
        let needed: UInt64 = (600 + 6400 + 1300 + 64) * mib
        #expect(z3.state.current >= needed)
    }
}
