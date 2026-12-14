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

/// The guest of the replay: the recorded workload (`BalloonReplayInput`) under a balloon the
/// policy sets, with the refault response of `BalloonReplayModel`.
///
/// Refaults are the recorded rate shifted by how much the size-dependent part changes:
/// `max(0, recorded - sizeRate(x under z4) + sizeRate(x here))`, times the per-tick factor.
/// Replaying z4's own sizes gives back the recorded rate; what the workload did on its own
/// (bring-up waves, the slow fall over the idle hours, drop_caches) stays in the residual.
struct BalloonReplayGuest {
    typealias Model = BalloonReplayModel
    static let pagesPerMiB = 256.0

    var size = Model.vmMiB
    var target = Model.vmMiB
    var file: Double
    var refaultPages = 0.0
    var stealPages = 0.0
    /// The size-dependent refault rate, following squeezes at once and room with a lag.
    var sizeRate = 0.0
    var noise: BalloonReplayNoise
    var lastRefault = 0.0
    /// Dropped cache (MiB) the workload has yet to read back, and what this tick dropped.
    var rereadPending = 0.0
    var dropped = 0.0
    var lastTarget = Model.vmMiB
    var oom = false
    /// Decay length of the size response (`BalloonReplayModel.fitLength` or `stepLength`).
    var length = BalloonReplayModel.fitLength

    init(seed: UInt64, input: BalloonReplayInput) {
        self.noise = BalloonReplayNoise(seed: seed)
        self.file = input.file
    }

    /// What the guest agent reports for the container cgroup (Apple's vminit: no active_file,
    /// shmem or file_mapped).
    func sample(_ input: BalloonReplayInput) -> BalloonSample {
        let mib = Double(BalloonPolicy.mib)
        let usage = (input.nonCache + file) * mib
        return BalloonSample(
            usage: UInt64(max(0, usage)),
            file: UInt64(file * mib),
            inactiveFile: UInt64(file * input.inactive * mib),
            pgstealDirect: UInt64(stealPages),
            refaultFile: UInt64(refaultPages)
        )
    }

    /// memory.reclaim of `bytes`: page cache leaves; the kernels in use count it as direct reclaim.
    mutating func reclaim(_ bytes: UInt64) {
        let dropped = min(file, Double(bytes) / Double(BalloonPolicy.mib))
        file -= dropped
        stealPages += dropped * Self.pagesPerMiB
        self.dropped += dropped
    }

    /// One tick: the balloon moves toward the target, the cache fits into what is left, and
    /// the workload refaults. Returns the refault rate (MiB/s).
    @discardableResult
    mutating func tick(_ input: BalloonReplayInput) -> Double {
        if target < lastTarget {
            // Only what free memory does not cover leaves the cache.
            let free = max(0, size - Model.memTotalGap - input.guest - file - Model.minFreeMiB)
            dropped += max(0, lastTarget - target - free)
        }
        lastTarget = target
        if dropped > 0 {
            rereadPending += dropped * Model.rereadShare(x: target - input.guest)
            dropped = 0
        }
        size = size > target ? max(target, size - Model.inflatePerTick) : target
        let room = size - Model.memTotalGap - input.guest - Model.minFreeMiB
        oom = room < 0
        let wanted = min(input.file, max(0, room))
        if file > wanted {
            let drop = file - wanted
            stealPages += max(0, drop - Model.kswapdPerTick) * Self.pagesPerMiB
            file = wanted
        } else {
            file = min(wanted, file + Model.refillPerTick)
        }
        let rate = refault(input)
        refaultPages += rate * Double(BalloonReplayInputs.tickSeconds) * Self.pagesPerMiB
        stealPages += rate * Double(BalloonReplayInputs.tickSeconds) * Self.pagesPerMiB * Model.directShare
        lastRefault = rate
        return rate
    }

    private mutating func refault(_ input: BalloonReplayInput) -> Double {
        let now = Model.sizeRate(x: size - input.guest, length: length)
        sizeRate = now > sizeRate ? now : sizeRate + (now - sizeRate) / Model.relaxTicks
        let recorded = Model.sizeRate(x: input.z4Target - input.guest, length: length)
        let reread = rereadPending / Model.rereadTicks
        rereadPending -= reread
        let seconds = Double(BalloonReplayInputs.tickSeconds)
        return max(0, input.refault - recorded + sizeRate) * noise.next() + reread / seconds
    }
}
