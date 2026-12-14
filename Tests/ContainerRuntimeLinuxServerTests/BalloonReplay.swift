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

/// Replays the z4 LDP trace through a policy (nil: no balloon, the VM stays full).
struct BalloonReplay {
    var settings: BalloonSettings?
    var guest: BalloonReplayGuest
    var state: BalloonState
    /// Per tick from `BalloonReplayInputs.firstTick`: guest size (MiB), refault rate (MiB/s),
    /// the decision's reason, the correction and the refault baseline (MiB per tick).
    var sizes: [Double] = []
    var refaults: [Double] = []
    var reasons: [BalloonDecision.Reason] = []
    var corrections: [Double] = []
    var baselines: [Double] = []
    var oomTicks = 0

    init(settings: BalloonSettings?, seed: UInt64 = 1, length: Double = BalloonReplayModel.fitLength) {
        self.settings = settings
        let first = BalloonReplayInputs.input(at: BalloonReplayInputs.firstTick)
        self.guest = BalloonReplayGuest(seed: seed, input: first)
        self.guest.length = length
        self.state = BalloonState(vmSize: settings?.vmSize ?? UInt64(BalloonReplayModel.vmMiB) << 20)
    }

    static func run(
        _ settings: BalloonSettings?,
        seed: UInt64 = 1,
        length: Double = BalloonReplayModel.fitLength
    ) -> BalloonReplay {
        var replay = BalloonReplay(settings: settings, seed: seed, length: length)
        for tick in BalloonReplayInputs.firstTick...BalloonReplayInputs.lastTick {
            replay.step(tick)
        }
        return replay
    }

    mutating func step(_ tick: Int) {
        let input = BalloonReplayInputs.input(at: tick)
        var reason = BalloonDecision.Reason.none
        if let settings {
            let (decision, next) = BalloonPolicy.step(sample: guest.sample(input), state: state, settings: settings)
            state = next
            reason = decision.reason
            if let bytes = decision.reclaimBytes {
                guest.reclaim(bytes)
            }
            if let target = decision.target {
                guest.target = Double(target >> 20)
                state = BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
            }
        }
        let rate = guest.tick(input)
        oomTicks += guest.oom ? 1 : 0
        sizes.append(guest.size)
        refaults.append(rate)
        reasons.append(reason)
        corrections.append(Double(state.correction >> 20))
        baselines.append(Double(state.refaultBaseline) / BalloonReplayGuest.pagesPerMiB)
    }

    /// Index into the per-tick arrays for a trace tick.
    static func index(_ tick: Int) -> Int {
        tick - BalloonReplayInputs.firstTick
    }

    static func range(_ from: Int, _ to: Int) -> Range<Int> {
        index(from)..<index(to)
    }
}
