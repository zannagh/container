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

/// An idle 10 GiB Kubernetes node (anon and kernel 5.8 GiB in the cgroup, 1.3 GiB of hot page
/// cache, 1.9 GiB of cache at the start) for 15 minutes, against a simulated guest.
struct BalloonOscillationTests {
    let mib = BalloonPolicyTests.mib
    let gib = BalloonPolicyTests.gib
    /// 15 minutes at 2 s ticks.
    let idleWindow = 450

    func idleNode(kernel: UInt64) -> SimulatedGuest {
        SimulatedGuest(vmSize: 10 * gib + 128 * mib, kernel: kernel * mib, anon: 5940 * mib, hot: 1331 * mib, file: 1976 * mib)
    }

    @Test func z1RulesOscillateOnAnIdleNode() {
        var sim = BalloonSimulation(guest: idleNode(kernel: 400), settings: BalloonSimulation.z1(BalloonPolicyTests.node()))
        sim.run(ticks: idleWindow)
        // Every shrink reclaims page cache, the reclaim reads as direct reclaim, and the
        // balloon deflates straight back to the full VM: about once a minute.
        #expect(sim.deflateCount() >= 10)
        #expect(sim.returnsToFull >= 10)
        #expect(sim.thrashCount() == 0)
    }

    @Test func z2RulesSettleOnAnIdleNode() {
        let settings = BalloonPolicyTests.node()
        var sim = BalloonSimulation(guest: idleNode(kernel: 400), settings: settings)
        sim.run(ticks: idleWindow)
        #expect(sim.deflateCount() == 0)
        #expect(sim.returnsToFull == 0)
        #expect(sim.thrashCount() == 0)
        #expect(sim.state.current == BalloonPolicy.target(sim.guest.sample, settings))
        #expect(sim.state.current < 8 * gib)
    }

    @Test func z1RulesOscillateWhenTheTargetRunsShort() {
        // More guest kernel memory than the overhead allows for: the computed target is
        // below what the guest needs, so shrinking to it causes real pressure.
        var sim = BalloonSimulation(guest: idleNode(kernel: 700), settings: BalloonSimulation.z1(BalloonPolicyTests.node()))
        sim.run(ticks: idleWindow)
        #expect(sim.deflateCount(from: 150) >= 5)
        #expect(sim.returnsToFull >= 10)
    }

    @Test func z2RulesLearnTheLevelThatRanShort() {
        var sim = BalloonSimulation(guest: idleNode(kernel: 700), settings: BalloonPolicyTests.node())
        sim.run(ticks: idleWindow)
        #expect(sim.deflateCount() <= 3)
        #expect(sim.deflateCount(from: 150) == 0)
        #expect(sim.thrashCount(from: 150) == 0)
        #expect(sim.returnsToFull == 0)
        // The guest needs kernel + anon + hot + free = 8035 MiB; the balloon stays close above it.
        let needed: UInt64 = (700 + 5940 + 1331 + 64) * mib
        #expect(sim.state.current >= needed)
        #expect(sim.state.current < needed + 512 * mib)
    }

    @Test func z2RulesStillAnswerRealPressure() {
        var sim = BalloonSimulation(guest: idleNode(kernel: 400), settings: BalloonPolicyTests.node())
        // After 10 minutes the hot cache grows by 1000 MiB.
        let extra = 1000 * mib
        sim.run(ticks: 1200) { (tick: Int, guest: inout SimulatedGuest) in
            if tick == 300 {
                guest.hot += extra
            }
        }
        #expect(sim.deflateCount(from: 300) >= 1)
        #expect(sim.deflates[300..<312].contains(true))
        #expect(sim.thrashCount(from: 300) <= 40)
        #expect(sim.thrashCount(from: 900) == 0)
        let needed: UInt64 = (400 + 5940 + 2331 + 64) * mib
        #expect(sim.state.current >= needed)
    }

    @Test func z2RulesSettleOnAnIdleService() {
        let settings = BalloonPolicyTests.service()
        let guest = SimulatedGuest(vmSize: settings.vmSize, kernel: 100 * mib, anon: 300 * mib, hot: 200 * mib, file: 1200 * mib)
        var z1 = BalloonSimulation(guest: guest, settings: BalloonSimulation.z1(settings))
        z1.run(ticks: idleWindow)
        #expect(z1.deflateCount() >= 10)
        var z2 = BalloonSimulation(guest: guest, settings: settings)
        z2.run(ticks: idleWindow)
        #expect(z2.deflateCount() == 0)
        #expect(z2.state.current == 940 * mib)
    }
}
