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

@testable import ContainerRuntimeLinuxServer

/// Busy idle 10 GiB Kubernetes nodes for the simulation: 6400 MiB of anon and kernel memory
/// in the cgroup, 1300 MiB of hot page cache, and `kernel` MiB outside the cgroup. With more
/// than about 400 MiB outside, the computed target sits below the idle working set.
enum BalloonScenarios {
    static let mib: UInt64 = 1 << 20
    static let gib: UInt64 = 1 << 30
    static let vmSize = 10 * gib + 128 * mib

    static func node(kernel: UInt64) -> SimulatedGuest {
        var guest = SimulatedGuest(vmSize: vmSize, kernel: kernel * mib, anon: 6400 * mib, hot: 1300 * mib, file: 2000 * mib)
        guest.refill = 16 * mib
        return guest
    }

    /// From `start` on, every `period` ticks a job allocates `spike` MiB over four ticks and
    /// frees it eight ticks later (or at the end of the period).
    static func spikes(spike: UInt64, period: Int, start: Int = 30) -> (Int, inout SimulatedGuest) -> Void {
        let ramp = 4
        let step = spike * mib / UInt64(ramp)
        return { (tick: Int, guest: inout SimulatedGuest) in
            guard tick >= start else {
                return
            }
            let phase = tick % period
            if phase < ramp {
                guest.anon += step
            }
            if phase == min(ramp + 8, period - 1) {
                guest.anon -= step * UInt64(ramp)
            }
        }
    }

    /// From `start` on, every `period` ticks four ticks of `perTick` MiB of direct reclaim
    /// that no balloon size removes (a child cgroup at its limit, a shrinker).
    static func reclaimBursts(perTick: UInt64, period: Int, start: Int) -> (Int, inout SimulatedGuest) -> Void {
        { (tick: Int, guest: inout SimulatedGuest) in
            if tick >= start && tick % period < 4 {
                guest.steal += perTick * mib / SimulatedGuest.page
            }
        }
    }

    /// Ticks in `range` where the target went down.
    static func shrinks(_ sim: BalloonSimulation, in range: Range<Int>) -> Int {
        range.filter { $0 > 0 && sim.targets[$0] < sim.targets[$0 - 1] }.count
    }
}
