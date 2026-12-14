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

import Foundation

@testable import ContainerRuntimeLinuxServer

/// Summary numbers of a replay over one window of trace ticks.
struct BalloonReplayMetrics: CustomStringConvertible {
    var meanSize: Double
    var minSize: Double
    var maxSize: Double
    var meanRefault: Double
    /// Highest 1-minute mean refault rate (MiB/s) in the window.
    var peakMinuteRefault: Double
    /// Minutes whose mean refault rate is above 5 MiB/s, as a share of the window.
    var minutesAbove5: Double
    var refaultDeflates: Int
    var burstDeflates: Int
    var returnsToFull: Int
    var correctionEnd: Double
    var baselineMax: Double
    var oomTicks: Int

    init(_ replay: BalloonReplay, from: Int, to: Int) {
        let range = BalloonReplay.range(from, to)
        let sizes = replay.sizes[range]
        let refaults = Array(replay.refaults[range])
        meanSize = sizes.reduce(0, +) / Double(sizes.count)
        minSize = sizes.min() ?? 0
        maxSize = sizes.max() ?? 0
        meanRefault = refaults.reduce(0, +) / Double(refaults.count)
        let minutes = stride(from: 0, to: refaults.count - 29, by: 30).map { start in
            refaults[start..<(start + 30)].reduce(0, +) / 30
        }
        peakMinuteRefault = minutes.max() ?? 0
        minutesAbove5 = Double(minutes.filter { $0 > 5 }.count) / Double(max(1, minutes.count))
        let reasons = replay.reasons[range]
        refaultDeflates = reasons.filter { $0 == .refault }.count
        burstDeflates = reasons.filter { $0 == .burst }.count
        let full = BalloonReplayModel.vmMiB
        returnsToFull = zip(sizes.dropLast(), sizes.dropFirst()).filter { $0 < full && $1 >= full }.count
        correctionEnd = replay.corrections[range].last ?? 0
        baselineMax = replay.baselines[range].max() ?? 0
        oomTicks = replay.oomTicks
    }

    var description: String {
        String(
            format: "size %.2f GiB (%.2f-%.2f), refault %.1f MiB/s (peak minute %.0f, %.0f%% of minutes > 5), "
                + "deflates refault %d burst %d, full %d, correction %.0f, baseline max %.0f MiB/tick, oom %d",
            meanSize / 1024, minSize / 1024, maxSize / 1024, meanRefault, peakMinuteRefault, 100 * minutesAbove5,
            refaultDeflates, burstDeflates, returnsToFull, correctionEnd, baselineMax, oomTicks)
    }
}

extension BalloonReplay {
    func metrics(from: Int, to: Int) -> BalloonReplayMetrics {
        BalloonReplayMetrics(self, from: from, to: to)
    }

    /// Idle after bring-up settled: Healthy + 15 min until drop_caches.
    var idle: BalloonReplayMetrics {
        metrics(from: BalloonReplayInputs.settledTick, to: BalloonReplayInputs.dropTick)
    }

    /// One line per controller event and every 5 minutes: the replay's own balloon log.
    func timeline() -> [String] {
        var lines: [String] = []
        let start = BalloonReplayInputs.firstTick
        for i in sizes.indices {
            let changed = i > 0 && (sizes[i] != sizes[i - 1] || corrections[i] != corrections[i - 1])
            guard changed || i % 150 == 0 else {
                continue
            }
            let seconds = (start + i) * BalloonReplayInputs.tickSeconds + 13 * 3600 + 47 * 60 + 17
            let clock = String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            let minute = refaults[max(0, i - 29)...i].reduce(0, +) / Double(min(30, i + 1))
            lines.append(
                String(
                    format: "%@ size %5.0f refault1m %6.1f %@ corr %5.0f base %4.0f", clock, sizes[i], minute,
                    reasons[i].rawValue, corrections[i], baselines[i]))
        }
        return lines
    }
}
