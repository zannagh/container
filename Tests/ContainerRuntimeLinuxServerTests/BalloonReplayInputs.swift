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

/// The recorded workload at one 2 s tick, interpolated between the 30 s samples of the z4 trace.
struct BalloonReplayInput {
    /// Guest memory that is not available, without the balloon (MiB): what the workload holds.
    var guest: Double
    /// The container cgroup's usage minus file (MiB), as the policy sees it.
    var nonCache: Double
    /// Page cache the workload keeps when it has room (MiB).
    var file: Double
    /// Inactive share of the file cache, 0...1.
    var inactive: Double
    /// Recorded refault rate (MiB/s) over the 30 s interval that holds this tick.
    var refault: Double
    /// The z4 target in force (MiB): the guest size under which `refault` was recorded.
    var z4Target: Double
}

enum BalloonReplayInputs {
    static let tickSeconds = 2
    static let samples = BalloonReplayTraceZ4.samples
    static let z4Targets = BalloonReplayTraceZ4.z4Targets

    /// Trace seconds since the controller started, and the ticks the replay covers.
    static var firstTick: Int { samples[0][0] / tickSeconds }
    static var lastTick: Int { samples[samples.count - 1][0] / tickSeconds }
    /// Phases (ticks): 41/41 Healthy at 14:12:14, 15 minutes after, drop_caches at 16:13:37.
    static let healthyTick = 1497 / tickSeconds
    static let settledTick = (1497 + 900) / tickSeconds
    static let dropTick = 8780 / tickSeconds

    static func input(at tick: Int) -> BalloonReplayInput {
        let seconds = Double(tick * tickSeconds)
        let upper = samples.firstIndex { Double($0[0]) >= seconds } ?? samples.count - 1
        let lower = max(0, upper - 1)
        let a = samples[lower]
        let b = samples[upper]
        let span = Double(b[0] - a[0])
        let w = span > 0 ? min(1, max(0, (seconds - Double(a[0])) / span)) : 1
        func lerp(_ column: Int) -> Double {
            Double(a[column]) + w * Double(b[column] - a[column])
        }
        return BalloonReplayInput(
            guest: lerp(1),
            nonCache: lerp(2),
            file: lerp(3),
            inactive: lerp(4) / 100,
            refault: Double(b[5]) / 10,
            z4Target: z4Target(at: seconds)
        )
    }

    static func z4Target(at seconds: Double) -> Double {
        var target = BalloonReplayModel.vmMiB
        for row in z4Targets where Double(row[0]) <= seconds {
            target = Double(row[1])
        }
        return target
    }
}
