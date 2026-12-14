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
import Testing

@testable import ContainerRuntimeLinuxServer

/// The z4 LDP trace replayed through the policies (see docs/balloon-replay.md).
struct BalloonReplayTests {
    static let node = BalloonPolicyTests.nodeZ5()
    static let z4 = BalloonSimulation.z4(node)
    static let z3 = BalloonSimulation.z3(node)
    static let seeds: [UInt64] = [1, 2, 3, 4, 5]

    static var settled: Int { BalloonReplayInputs.settledTick }
    static var drop: Int { BalloonReplayInputs.dropTick }
    /// 15:15, after which z4's correction climbed.
    static let late = (15 * 3600 + 15 * 60 - (13 * 3600 + 47 * 60 + 17)) / 2

    static let z4Runs = seeds.map { BalloonReplay.run(z4, seed: $0) }
    static let z3Runs = seeds.map { BalloonReplay.run(z3, seed: $0) }
    static let z5Runs = seeds.map { BalloonReplay.run(node, seed: $0) }
    /// z5 with a 128 MiB/tick budget: the point on the size response at z4's footprint.
    static let z5At128 = budget(128)
    static let z5At128Runs = seeds.map { BalloonReplay.run(z5At128, seed: $0) }

    static func budget(_ mibPerTick: UInt64) -> BalloonSettings {
        var settings = node
        settings.refaultBudgetPages = mibPerTick * 256
        return settings
    }

    static func mean(_ runs: [BalloonReplay], _ value: (BalloonReplayMetrics) -> Double) -> Double {
        runs.map { value($0.idle) }.reduce(0, +) / Double(runs.count)
    }

    // The real run is one sample of a chaotic process: shapes must show in most seeds, not all.

    @Test func z4BringUpRefaultsBecomeABaselineThatSwallowsIdleReReads() {
        let shown = Self.z4Runs.filter { replay in
            let idle = BalloonReplay.range(Self.settled, Self.drop)
            let quiet = idle.filter { replay.refaults[$0] * 2 <= replay.baselines[$0] + 4 }.count
            // A baseline from the bring-up rounds is in place when idle starts (z4: 152 MiB/tick),
            // re-reads run at tens of MiB/s, and most idle ticks pass as quiet under it.
            return replay.baselines[BalloonReplay.index(Self.settled)] >= 64 && replay.idle.meanRefault >= 20
                && Double(quiet) / Double(idle.count) >= 0.5
        }
        #expect(shown.count >= 4)
        #expect(Self.z4Runs.allSatisfy { $0.idle.oomTicks == 0 && $0.idle.meanRefault >= 20 })
    }

    @Test func z4CorrectionClimbsLateInIdle() {
        // z4: 512 until 15:18, then 1536 (and 2170 after drop_caches), after a refault deflate.
        let shown = Self.z4Runs.filter { replay in
            let before = replay.corrections[BalloonReplay.index(Self.late)]
            let after = replay.corrections[BalloonReplay.index(Self.drop) - 1]
            return after >= before + 256 && replay.metrics(from: Self.late, to: Self.drop).refaultDeflates >= 1
        }
        #expect(shown.count >= 3)
    }

    @Test func z3ProbeThrashesUnanswered() {
        // z3 learns a correction in bring-up and halves it every 30 minutes; below the working set
        // the guest thrashes (z3: ~460 MiB/s) and no refault deflate answers it.
        for replay in Self.z3Runs {
            #expect(replay.idle.meanRefault >= 150)
            #expect(replay.idle.refaultDeflates == 0)
            #expect(replay.idle.oomTicks == 0)
        }
        let probed = Self.z3Runs.filter { replay in
            let probe = (Self.settled..<Self.drop).first {
                replay.corrections[BalloonReplay.index($0)] < replay.corrections[BalloonReplay.index($0) - 1]
            }
            guard let probe else {
                return false
            }
            return replay.metrics(from: probe + 150, to: Self.drop).meanRefault >= 150
        }
        #expect(probed.count >= 3)
    }

    @Test func z5HoldsZ4FootprintWithoutBaselineOrBursts() {
        // On the trace's size response a smaller size costs refaults: at 128 MiB/tick z5 sits at
        // z4's footprint or below and pays a few MiB/s for it, without z4's baseline, deflates and ratchet.
        #expect(Self.mean(Self.z5At128Runs) { $0.meanSize } <= Self.mean(Self.z4Runs) { $0.meanSize })
        #expect(Self.mean(Self.z5At128Runs) { $0.meanRefault } <= Self.mean(Self.z4Runs) { $0.meanRefault } + 6)
        #expect(Self.mean(Self.z5At128Runs) { $0.peakMinuteRefault } < Self.mean(Self.z4Runs) { $0.peakMinuteRefault })
        Self.expectClean(Self.z5At128Runs)
    }

    @Test func z5DefaultBuysFewerReReadsWithSomeRoom() {
        // The default budget (96 MiB/tick) holds a few hundred MiB more than z4 for fewer re-reads.
        #expect(Self.mean(Self.z5Runs) { $0.meanSize } <= Self.mean(Self.z4Runs) { $0.meanSize } + 512)
        #expect(Self.mean(Self.z5Runs) { $0.meanRefault } < Self.mean(Self.z4Runs) { $0.meanRefault })
        #expect(Self.mean(Self.z5Runs) { $0.peakMinuteRefault } < Self.mean(Self.z4Runs) { $0.peakMinuteRefault })
        // With the lower budget, per-tick pressure starts lower (2 x 96 + 32 MiB/tick): a recorded
        // burst such as 15:17's may get a deflate, which is an answer, not a ratchet.
        for replay in Self.z5Runs {
            #expect(replay.idle.refaultDeflates <= 2)
            #expect(replay.idle.burstDeflates == 0)
            #expect(replay.idle.returnsToFull == 0)
            #expect(replay.baselines.allSatisfy { $0 == 0 })
            #expect(replay.oomTicks == 0)
        }
    }

    static func expectClean(_ runs: [BalloonReplay]) {
        for replay in runs {
            let idle = replay.idle
            #expect(idle.refaultDeflates + idle.burstDeflates == 0)
            #expect(idle.returnsToFull == 0)
            // Bring-up refaults define no baseline.
            #expect(replay.baselines.allSatisfy { $0 == 0 })
            #expect(replay.oomTicks == 0)
        }
    }

    @Test func z5StaysCleanWhereRoomHelpsLess() {
        // The target steps alone suggest a weaker size response (L near 2300 MiB, not 1401). z5
        // must still set no baseline and never deflate or go back to full, at about z4's point
        // on the size response.
        let z4 = Self.seeds.map { BalloonReplay.run(Self.z4, seed: $0, length: BalloonReplayModel.stepLength) }
        let z5 = Self.seeds.map { BalloonReplay.run(Self.z5At128, seed: $0, length: BalloonReplayModel.stepLength) }
        for replay in z5 {
            #expect(replay.idle.refaultDeflates + replay.idle.burstDeflates == 0)
            #expect(replay.idle.returnsToFull == 0)
            #expect(replay.baselines.allSatisfy { $0 == 0 })
            #expect(replay.oomTicks == 0)
        }
        #expect(Self.mean(z5) { $0.meanSize } <= Self.mean(z4) { $0.meanSize } + 256)
        #expect(Self.mean(z5) { $0.meanRefault } <= Self.mean(z4) { $0.meanRefault } + 2)
    }

    @Test func noSizeBelowTheFullVMGetsIdleReReadsUnder5MiBps() {
        // Extrapolated from the trace's size response, the full VM keeps 15-20 MiB/s of idle
        // re-reads in the model. No stock run recorded refaults: this is the model's claim,
        // not a measurement, and the LDP has to check it.
        let stock = BalloonReplay.run(nil).idle
        #expect(stock.meanRefault > 5)
        #expect(stock.meanSize == BalloonReplayModel.vmMiB)
    }

    /// `BALLOON_REPLAY_PRINT=1 swift test --filter BalloonReplayTests` prints the table
    /// (and with `BALLOON_REPLAY_TIMELINE=1` the replayed balloon log of seed 1).
    @Test func printTable() {
        guard ProcessInfo.processInfo.environment["BALLOON_REPLAY_PRINT"] != nil else {
            return
        }
        var variants: [(String, BalloonSettings?)] = [("stock", nil), ("z3", Self.z3), ("z4", Self.z4), ("z5", Self.node)]
        for mibPerTick in [64, 128, 160] {
            var z5 = Self.node
            z5.refaultBudgetPages = UInt64(mibPerTick) * 256
            variants.append(("z5 budget \(mibPerTick)", z5))
        }
        for length in [BalloonReplayModel.fitLength, BalloonReplayModel.stepLength] {
            print("-- size response length \(Int(length)) MiB")
            printRows(variants, length: length)
        }
    }

    func printRows(_ variants: [(String, BalloonSettings?)], length: Double) {
        for (name, settings) in variants {
            for seed in Self.seeds {
                let replay = BalloonReplay.run(settings, seed: seed, length: length)
                if seed == 1, length == BalloonReplayModel.fitLength, ProcessInfo.processInfo.environment["BALLOON_REPLAY_TIMELINE"] != nil {
                    print("== \(name)")
                    for line in replay.timeline() {
                        print(line)
                    }
                }
                print("\(name) seed \(seed) idle: \(replay.idle)")
            }
        }
    }
}
