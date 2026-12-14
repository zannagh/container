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

/// The z5 refault budget on the synthetic scenarios of `BalloonThrashTests`.
struct BalloonBudgetTests {
    let mib = BalloonScenarios.mib
    let gib = BalloonScenarios.gib
    let settings = BalloonPolicyTests.nodeZ5()

    var idle: Range<Int> { BalloonScenarios.bringUp..<BalloonScenarios.idleEnd }
    var busy: Range<Int> { BalloonScenarios.idleEnd..<BalloonScenarios.busyEnd }
    var idleAgain: Range<Int> { BalloonScenarios.busyEnd..<BalloonScenarios.dayEnd }

    /// Runs `ticks` and returns the simulation with the refaulted MiB of every tick.
    func run(
        _ guest: SimulatedGuest,
        ticks: Int,
        _ before: @escaping (Int, inout SimulatedGuest) -> Void
    ) -> (BalloonSimulation, [Double]) {
        var sim = BalloonSimulation(guest: guest, settings: settings)
        var last: UInt64 = 0
        var perTick: [Double] = []
        sim.run(ticks: ticks) { (tick: Int, guest: inout SimulatedGuest) in
            perTick.append(Double(guest.refault - last) * Double(SimulatedGuest.page) / Double(mib))
            last = guest.refault
            before(tick, &guest)
        }
        perTick.append(Double(sim.guest.refault - last) * Double(SimulatedGuest.page) / Double(mib))
        return (sim, Array(perTick.dropFirst()))
    }

    func mean(_ values: [Double], _ range: Range<Int>) -> Double {
        values[range].reduce(0, +) / Double(range.count)
    }

    var budgetMiB: Double { Double(settings.refaultBudgetPages * SimulatedGuest.page) / Double(mib) }

    @Test func stackDayStaysWithinTheBudgetBelowZ4() {
        // SimulatedGuest re-reads every MiB the hot set is short each tick, so it counts any
        // shortfall as thrash; the budget accepts a shortfall up to its level as the price of
        // the size. Idle stays inside it, smaller than z4, with no baseline and no return to full.
        let (sim, refaults) = run(BalloonScenarios.stack(), ticks: BalloonScenarios.dayEnd, BalloonScenarios.stackDay())
        var z4 = BalloonSimulation(guest: BalloonScenarios.stack(), settings: BalloonPolicyTests.node())
        z4.run(ticks: BalloonScenarios.dayEnd, before: BalloonScenarios.stackDay())
        #expect(mean(refaults, idle) <= budgetMiB)
        #expect(mean(refaults, idleAgain) <= budgetMiB)
        #expect(BalloonScenarios.mean(sim, in: idle) < BalloonScenarios.mean(z4, in: idle))
        #expect(sim.returnsToFull == 0)
        #expect(sim.state.refaultBaseline == 0)
    }

    @Test func refaultsUnderTheBudgetNeedNoBaseline() {
        // A pod re-reads 64 MiB a tick at its own limit from minute 20: under the budget it is a
        // price the node pays, and the node stays small.
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 450), settings: settings)
        sim.run(ticks: 7200, before: BalloonScenarios.podRefaults(perTick: 64, start: 600))
        #expect(sim.deflateCount(from: 600) <= 2)
        #expect(sim.state.refaultBaseline == 0)
        #expect(sim.returnsToFull == 0)
        #expect(sim.targets[3600...].allSatisfy { $0 < 8500 * mib })
    }

    @Test func refaultsAboveTheBudgetThatRoomDoesNotLowerBecomeTheBaseline() {
        // 300 MiB a tick that no size removes: two budget steps, no fall, so they are given back
        // and the median becomes the baseline.
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 450), settings: settings)
        sim.run(ticks: 7200, before: BalloonScenarios.podRefaults(perTick: 300, start: 600))
        #expect(sim.state.refaultBaseline >= 250 * mib / SimulatedGuest.page)
        #expect(sim.returnsToFull == 0)
        #expect(sim.targets[3600...].allSatisfy { $0 < 9000 * mib })
    }

    @Test func steadyRefaultsFromTheStartDoNotKeepTheVMFull() {
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 450), settings: settings)
        sim.run(ticks: 1800, before: BalloonScenarios.podRefaults(perTick: 8, start: 0))
        #expect(sim.targets[900] < 8500 * mib)
        #expect(sim.returnsToFull == 0)
    }

    @Test func thrashAboveTheBudgetIsAnsweredDownToIt() {
        // The working set grows by 1600 MiB and kswapd absorbs all of it: refaults only.
        var guest = BalloonScenarios.stack()
        guest.kswapd = 4 * gib
        let (sim, refaults) = run(guest, ticks: 2700) { (tick: Int, guest: inout SimulatedGuest) in
            if tick == 900 {
                guest.hot += 1600 * mib
            }
        }
        #expect(refaults[900..<960].max() ?? 0 >= 1000)
        // The set needs most of the VM: reaching the full size here is the right answer.
        #expect(mean(refaults, 1300..<2700) <= budgetMiB)
        #expect(sim.state.refaultBaseline == 0)
    }

    @Test func recurringRefaultBurstsDoNotRatchet() {
        var sim = BalloonSimulation(guest: BalloonScenarios.node(kernel: 450), settings: settings)
        sim.run(ticks: 7200) { (tick: Int, guest: inout SimulatedGuest) in
            if tick >= 600 && tick % 300 < 60 {
                guest.refault += 80 * mib / SimulatedGuest.page
            }
        }
        #expect(sim.returnsToFull == 0)
        #expect(sim.targets[7000..<7200].allSatisfy { $0 < 8500 * mib })
    }
}
