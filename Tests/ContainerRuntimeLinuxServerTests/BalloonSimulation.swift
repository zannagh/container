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

/// Drives `BalloonPolicy` against a `SimulatedGuest` the way `BalloonController` does:
/// sample, decide, reclaim, set the target, then let one interval pass.
struct BalloonSimulation {
    var guest: SimulatedGuest
    var settings: BalloonSettings
    var state: BalloonState
    /// Per tick: the accepted target, whether the policy deflated for pressure, whether the guest thrashed.
    var targets: [UInt64] = []
    var deflates: [Bool] = []
    var thrash: [Bool] = []

    init(guest: SimulatedGuest, settings: BalloonSettings) {
        self.guest = guest
        self.settings = settings
        self.state = BalloonState(vmSize: settings.vmSize)
    }

    /// Runs `ticks` intervals; `before` may change the guest at the start of a tick (given its index).
    mutating func run(ticks: Int, before: ((Int, inout SimulatedGuest) -> Void)? = nil) {
        for _ in 0..<ticks {
            let index = targets.count
            before?(index, &guest)
            let (decision, next) = BalloonPolicy.step(sample: guest.sample, state: state, settings: settings)
            state = next
            if let bytes = decision.reclaimBytes {
                guest.reclaim(bytes)
            }
            if let target = decision.target {
                guest.target = target
                state = BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
            }
            deflates.append(decision.reason == .burst || decision.reason == .refault)
            thrash.append(guest.tick())
            targets.append(state.current)
        }
    }

    func deflateCount(from start: Int = 0) -> Int {
        deflates[start...].filter { $0 }.count
    }

    func thrashCount(from start: Int = 0) -> Int {
        thrash[start...].filter { $0 }.count
    }

    /// How often the target went back to the full VM size from below.
    var returnsToFull: Int {
        zip(targets.dropLast(), targets.dropFirst()).filter { $0 < settings.vmSize && $1 == settings.vmSize }.count
    }

    /// Ticks in `range` where the guest thrashed.
    func thrashCount(in range: Range<Int>) -> Int {
        thrash[range].filter { $0 }.count
    }

    /// The release 3 (z3) rules expressed in today's settings: refaults are no signal at all,
    /// no working set floor, and the correction is halved every `learnTicks` whatever happens.
    static func z3(_ settings: BalloonSettings) -> BalloonSettings {
        var s = z4(settings)
        s.refaultPages = .max
        s.refaultQuietPages = .max
        s.workingSetMargin = nil
        s.maxProbeBackoff = 0
        return s
    }

    /// The release 4 (z4) rules expressed in today's settings: no refault budget, so refaults
    /// below the pressure level are quiet against a baseline the first rounds set.
    static func z4(_ settings: BalloonSettings) -> BalloonSettings {
        var s = settings
        s.refaultBudgetPages = 0
        return s
    }

    /// The release 1 (z1) rules expressed in today's settings: any single tick of direct
    /// reclaim deflates by the full step at once, even during a hold; the controller's own
    /// reclaim and shrinks count as pressure; fixed hold; nothing learned; no finer steps.
    static func z1(_ settings: BalloonSettings) -> BalloonSettings {
        var s = z2(settings)
        s.pressureTicks = 1
        s.pressureWindow = 1
        s.minGrow = s.burstGrow
        s.deflateGapTicks = 0
        s.maxHoldTicks = s.holdTicks
        s.settleTicks = 0
        s.fineStep = s.shrinkStep
        return s
    }

    /// The release 2 (z2) rules expressed in today's settings: an episode never closes, so
    /// the streak (and with it the hold) only ends after `quietTicks` without a deflate, and
    /// nothing is learned. z2 also kept shrinks above the last level that ran short for
    /// 30 minutes; within a hold, as in the ratchet, that makes no difference.
    static func z2(_ settings: BalloonSettings) -> BalloonSettings {
        var s = z3(settings)
        s.verifyTicks = 0
        s.persistTicks = 0
        return s
    }
}
