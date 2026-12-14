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

/// The guest response model of the replay, calibrated on the z4 LDP trace. All sizes in MiB,
/// rates in MiB/s. docs/balloon-replay.md derives every constant.
enum BalloonReplayModel {
    static let vmMiB = 10368.0
    /// vmMiB minus the guest's MemTotal (10070 MiB): memory the guest never sees.
    static let memTotalGap = 298.0
    /// Free memory the guest keeps; less than this left for cache and the guest is out of memory.
    static let minFreeMiB = 64.0
    /// How fast the balloon inflates, per 2 s tick; deflates are immediate.
    static let inflatePerTick = 256.0
    /// Cache the background reclaimer (kswapd) drops per tick before the rest is direct reclaim.
    static let kswapdPerTick = 192.0
    /// How fast the cache grows back toward what the workload wants, per tick (after drop_caches
    /// the trace shows 1372 -> 2245 MiB in 73 s).
    static let refillPerTick = 24.0
    /// Direct reclaim as a share of refaults at steady state (trace: pgsteal_direct / refault
    /// 0.6-0.7 % in the idle rate windows).
    static let directShare = 0.01
    /// What a shrink or a trim takes out of the cache (the reclaimed cache, and the part of a
    /// target step that free memory does not cover), the workload reads back within about
    /// `rereadTicks`, as a share that grows near the edge:
    /// `min(0.75, 0.15 + 0.6 * exp(-(x - 2500) / 700))` at room x after the step. Points:
    /// bring-up 13:50:04 and 13:52:23 (x near 7000): 42 of ~720 and 196 of ~1000 MiB came back;
    /// 14:13:38 (x near 3100): ~440 of ~1000 MiB; 14:20:43 (x near 2560): ~725 of ~960 MiB within
    /// 9 s. These blips keep raw refaults above the quiet level and space z4's shrinks 140-160 s.
    static let rereadTicks = 8.0

    static func rereadShare(x: Double) -> Double {
        min(0.75, 0.15 + 0.6 * exp(-(x - 2500) / 700))
    }

    /// Idle size response: ln(rate) fitted on x = guest size - guestMiB and time over every idle
    /// sample (Healthy + 60 s until drop_caches). The rate at x = 2200 MiB and its decay length;
    /// the -17 %/h time trend stays in the residual. The idle samples sit in two clusters
    /// (x 2.0-2.4 and 2.9-3.3 GiB) and the target steps alone suggest a weaker response
    /// (15:17: L near 2300), so the replay runs at `stepLength` too.
    static let fitRate = 46.6
    static let fitX = 2200.0
    static let fitLength = 1401.0
    static let stepLength = 2300.0
    /// Below `cliffX` the hot file set no longer fits. Placed from z3's summary only (no z3
    /// trace): the slope makes x = 1700 MiB give z3's ~460 MiB/s. Nothing pins x = 1700 down
    /// (z3's footprint allows 1350-2050), so z3's thrash size is put in, not predicted.
    static let cliffX = 2000.0
    static let cliffAnchorX = 1700.0
    static let cliffAnchorRate = 460.0
    /// Refaults follow a squeeze at once but fall back over this many ticks once room comes
    /// back (trace, 15:17: 116 -> 110 -> 64 -> 26 MiB/s in the 30 s samples after +1 GiB).
    static let relaxTicks = 15.0

    /// Within a 30 s sample, per-tick refaults vary: a log-normal factor with mean 1, independent
    /// per tick (sustained swings are already in the 30 s series). z4 held baselines of 142-207
    /// MiB/tick, about twice the 100-110 MiB/tick idle mean, for an hour: the 60-tick maximum
    /// stayed near 2x the mean. Yet 3 of 5 ticks above 2.3x the mean (its pressure level) came
    /// only once in 54 minutes. Independent ticks with sigma 0.5 give both; correlated noise
    /// that reaches the same maximum gives sustained runs every few minutes.
    static let noiseSigma = 0.5
    static let noiseRho = 0.0

    /// The refault rate the guest shows at room `x` above what it holds, at steady state, for a
    /// decay length `length` of the size response.
    static func sizeRate(x: Double, length: Double = fitLength) -> Double {
        let smooth = { (x: Double) in fitRate * exp(-(x - fitX) / length) }
        let slope = (cliffAnchorRate - smooth(cliffAnchorX)) / (cliffX - cliffAnchorX)
        return smooth(x) + slope * max(0, cliffX - x)
    }
}

/// A deterministic log-normal AR(1) factor with mean 1 (SplitMix64 + Box-Muller).
struct BalloonReplayNoise {
    var state: UInt64
    var level = 0.0
    let sigma: Double
    let rho: Double

    init(seed: UInt64, sigma: Double = BalloonReplayModel.noiseSigma, rho: Double = BalloonReplayModel.noiseRho) {
        self.state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 1
        self.sigma = sigma
        self.rho = rho
    }

    mutating func uniform() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return (Double(z >> 11) + 0.5) / Double(1 << 53)
    }

    mutating func next() -> Double {
        let gauss = (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform())
        level = rho * level + (1 - rho * rho).squareRoot() * gauss
        return exp(sigma * level - sigma * sigma / 2)
    }
}
