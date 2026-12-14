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

/// The idle page cache thrash z3 showed on the 41-app stack: the correction probe squeezes the
/// guest below its file working set, kswapd keeps dropping it, the workload keeps reading it
/// again, and since that is refaults and not direct reclaim no deflate answers it.
struct BalloonThrashTests {
    let mib = BalloonScenarios.mib
    let gib = BalloonScenarios.gib

    func day(_ settings: BalloonSettings) -> BalloonSimulation {
        var sim = BalloonSimulation(guest: BalloonScenarios.stack(), settings: settings)
        sim.run(ticks: BalloonScenarios.dayEnd, before: BalloonScenarios.stackDay())
        return sim
    }

    var idle: Range<Int> { BalloonScenarios.bringUp..<BalloonScenarios.idleEnd }
    var busy: Range<Int> { BalloonScenarios.idleEnd..<BalloonScenarios.busyEnd }
    var idleAgain: Range<Int> { BalloonScenarios.busyEnd..<BalloonScenarios.dayEnd }

    @Test func z1AndZ2RulesOnTheStackDay() {
        let z1 = day(BalloonSimulation.z1(BalloonPolicyTests.node()))
        #expect(z1.returnsToFull >= 100)
        let z2 = day(BalloonSimulation.z2(BalloonPolicyTests.node()))
        #expect(z2.thrashCount(in: idle) >= 2000)
        #expect(z2.returnsToFull >= 1)
    }

    @Test func z3RulesThrashOnceTheProbeGoesBelowTheWorkingSet() {
        let z3 = day(BalloonSimulation.z3(BalloonPolicyTests.node()))
        // The first 40 idle minutes are fine; then a probe halves the correction below the
        // working set and the guest thrashes for the rest of the idle phase, unanswered.
        let early = BalloonScenarios.bringUp..<(BalloonScenarios.bringUp + 1200)
        let late = (BalloonScenarios.bringUp + 1200)..<BalloonScenarios.idleEnd
        #expect(z3.thrashCount(in: early) == 0)
        #expect(z3.thrashCount(in: late) >= 1200)
        #expect(z3.deflates[late].filter { $0 }.count <= 1)
    }

    @Test func z4RulesAnswerTheThrashAndKeepTheFootprint() {
        let z3 = day(BalloonSimulation.z3(BalloonPolicyTests.node()))
        let z4 = day(BalloonPolicyTests.node())
        #expect(z4.thrashCount(in: idle) <= 20)
        #expect(z4.thrashCount(in: busy) <= 20)
        #expect(z4.thrashCount(in: idleAgain) == 0)
        #expect(z4.returnsToFull == 0)
        // Bring-up costs the same; idle holds the working set, a few hundred MiB above the
        // thrashing z3, and stays well below the 10 GiB VM.
        let bringUp = 150..<BalloonScenarios.bringUp
        #expect(BalloonScenarios.mean(z4, in: bringUp) <= BalloonScenarios.mean(z3, in: bringUp) + 64 * mib)
        #expect(BalloonScenarios.mean(z4, in: idle) < 8700 * mib)
        #expect(z4.targets[idle].allSatisfy { $0 < 8800 * mib })
        #expect(BalloonScenarios.mean(z4, in: busy) < 9300 * mib)
        #expect(BalloonScenarios.mean(z4, in: idleAgain) < 8800 * mib)
        // Two probes in a row were too low: the next ones wait 4 times as long.
        #expect(z4.state.probeFailures >= 1)
    }

    @Test func refaultsNoSizeRemovesStayBounded() {
        // From 20 minutes on a pod re-reads 64 MiB a tick at its own limit, for four hours.
        let settings = BalloonPolicyTests.node()
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 450), settings: settings)
        sim.run(ticks: 7200, before: BalloonScenarios.podRefaults(perTick: 64, start: 600))
        #expect(sim.state.refaultBaseline == 64 * mib / SimulatedGuest.page)
        // Two refault deflates when the pod starts; later ones are the correction probes.
        #expect(sim.deflates[600..<1200].filter { $0 }.count <= settings.maxRefaultDeflates)
        #expect(sim.returnsToFull == 0)
        #expect(sim.targets.dropFirst(450).allSatisfy { $0 < 9500 * mib })
        #expect(sim.targets[3600...].allSatisfy { $0 < 8500 * mib })
    }

    @Test func thrashLargerThanTwoDeflatesIsAnsweredInFull() {
        // The working set grows by 1600 MiB and kswapd absorbs all of it: refaults only.
        var guest = BalloonScenarios.stack()
        guest.kswapd = 4 * gib
        var sim = BalloonSimulation(guest: guest, settings: BalloonPolicyTests.node())
        sim.run(ticks: 1800) { (tick: Int, guest: inout SimulatedGuest) in
            if tick == 900 {
                guest.hot += 1600 * mib
            }
        }
        #expect(sim.thrashCount(in: 900..<1000) <= 30)
        #expect(sim.thrashCount(in: 1000..<1800) == 0)
        #expect(sim.state.refaultBaseline == 0)
        var z3 = BalloonSimulation(guest: guest, settings: BalloonSimulation.z3(BalloonPolicyTests.node()))
        z3.run(ticks: 1800) { (tick: Int, guest: inout SimulatedGuest) in
            if tick == 900 {
                guest.hot += 1600 * mib
            }
        }
        #expect(z3.thrashCount(in: 1000..<1800) == 800)
    }

    @Test func recurringRefaultBurstsNoSizeRemovesDoNotRatchet() {
        // Four hours; every 10 minutes a pod re-reads 80 MiB a tick for two minutes at its own limit.
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 450), settings: BalloonPolicyTests.node())
        sim.run(ticks: 7200) { (tick: Int, guest: inout SimulatedGuest) in
            if tick >= 600 && tick % 300 < 60 {
                guest.refault += 80 * mib / SimulatedGuest.page
            }
        }
        // Each burst borrows at most two deflates; none of it is learned.
        #expect(sim.state.correction <= 128 * mib)
        #expect(sim.targets.dropFirst(150).allSatisfy { $0 < 9500 * mib })
        #expect(sim.returnsToFull == 0)
        #expect(sim.targets[7000..<7200].allSatisfy { $0 < 8500 * mib })
    }

    @Test func steadyRefaultsFromTheStartDoNotKeepTheVMFull() {
        // 8 MiB of refaults a tick from boot: above the quiet level, below pressure.
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 450), settings: BalloonPolicyTests.node())
        sim.run(ticks: 1800, before: BalloonScenarios.podRefaults(perTick: 8, start: 0))
        #expect(sim.targets[450] < 8500 * mib)
        #expect(sim.returnsToFull == 0)
    }
}
