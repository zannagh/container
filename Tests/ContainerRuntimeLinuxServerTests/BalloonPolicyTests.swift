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

struct BalloonPolicyTests {
    static let mib: UInt64 = 1 << 20
    static let gib: UInt64 = 1 << 30

    /// A 2 GiB service VM with the service defaults.
    static func service(vmSize: UInt64 = 2 * gib + 128 * mib) -> BalloonSettings {
        BalloonSettings(vmSize: vmSize, floor: 256 * mib, headroom: 256 * mib, cacheKeep: 256 * mib, maxCache: gib, shrinkStep: 0)
    }

    /// A 10 GiB Kubernetes node with the node defaults.
    static func node(vmSize: UInt64 = 10 * gib + 128 * mib) -> BalloonSettings {
        var settings = BalloonSettings(vmSize: vmSize, floor: 2 * gib, headroom: gib, cacheKeep: 256 * mib, maxCache: gib, shrinkStep: 512 * mib)
        settings.workingSetMargin = BalloonSettings.nodeWorkingSetMargin
        return settings
    }

    /// The same node with the z5 refault budget, as `BalloonLabels` sets it for nodes. `node()`
    /// keeps the z4 rules that the older scenario tests pin.
    static func nodeZ5(vmSize: UInt64 = 10 * gib + 128 * mib) -> BalloonSettings {
        var settings = node(vmSize: vmSize)
        settings.refaultBudgetPages = BalloonSettings.nodeRefaultBudgetPages
        return settings
    }

    /// anon/kernel + file cache, with a mapped part of the cache.
    static func sample(nonCache: UInt64, file: UInt64 = 0, mapped: UInt64 = 0, shmem: UInt64 = 0, steal: UInt64 = 0) -> BalloonSample {
        BalloonSample(usage: nonCache + file, file: file, shmem: shmem, fileMapped: mapped, pgstealDirect: steal)
    }

    /// Runs ticks with the same sample, applying every target as accepted.
    static func run(
        _ sample: BalloonSample,
        ticks: Int,
        state: BalloonState,
        settings: BalloonSettings
    ) -> (decisions: [BalloonDecision], state: BalloonState) {
        var state = state
        var decisions: [BalloonDecision] = []
        for _ in 0..<ticks {
            let (decision, next) = BalloonPolicy.step(sample: sample, state: state, settings: settings)
            state = next
            if let target = decision.target {
                state = BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
            }
            decisions.append(decision)
        }
        return (decisions, state)
    }

    // MARK: target

    @Test func targetIsNonCachePlusAllowanceHeadroomAndOverhead() {
        let settings = Self.service()
        let s = Self.sample(nonCache: 300 * Self.mib, file: 1200 * Self.mib, mapped: 40 * Self.mib)
        // 300 + max(256, 40) + 256 + 128
        #expect(BalloonPolicy.target(s, settings) == 940 * Self.mib)
    }

    @Test func activeCacheDoesNotRaiseTarget() {
        let settings = Self.service()
        let small = Self.sample(nonCache: 300 * Self.mib, file: 100 * Self.mib, mapped: 50 * Self.mib)
        let large = Self.sample(nonCache: 300 * Self.mib, file: 1500 * Self.mib, mapped: 50 * Self.mib)
        #expect(BalloonPolicy.target(small, settings) == BalloonPolicy.target(large, settings))
    }

    @Test func shmemCountsAsUnreclaimable() {
        let settings = Self.service()
        let without = Self.sample(nonCache: 300 * Self.mib, file: 600 * Self.mib)
        let with = Self.sample(nonCache: 300 * Self.mib, file: 600 * Self.mib, shmem: 300 * Self.mib)
        #expect(BalloonPolicy.target(with, settings) == BalloonPolicy.target(without, settings) + 300 * Self.mib)
        #expect(BalloonPolicy.floor(with) == 600 * Self.mib)
    }

    @Test func allowanceClampsMappedCache() {
        let settings = Self.service()
        #expect(BalloonPolicy.allowance(Self.sample(nonCache: 0, file: gibs(2), mapped: 10 * Self.mib), settings) == 256 * Self.mib)
        #expect(BalloonPolicy.allowance(Self.sample(nonCache: 0, file: gibs(2), mapped: 700 * Self.mib), settings) == 700 * Self.mib)
        #expect(BalloonPolicy.allowance(Self.sample(nonCache: 0, file: gibs(3), mapped: gibs(2)), settings) == Self.gib)
    }

    @Test func allowanceFallsBackToHalfTheActiveCache() {
        let settings = Self.service()
        // An agent without file_mapped/active_file: active = file - inactive_file.
        let s = BalloonSample(usage: 3 * Self.gib, file: 1600 * Self.mib, inactiveFile: 400 * Self.mib)
        #expect(BalloonPolicy.allowance(s, settings) == 600 * Self.mib)
    }

    @Test func targetRoundsUpToMiB() {
        let settings = Self.service()
        let s = BalloonSample(usage: 300 * Self.mib + 1, file: 0)
        #expect(BalloonPolicy.target(s, settings) % Self.mib == 0)
        #expect(BalloonPolicy.target(s, settings) == (300 + 1 + 256 + 256 + 128) * Self.mib)
    }

    @Test func targetClampsToFloorAndVMSize() {
        let settings = Self.node()
        #expect(BalloonPolicy.target(Self.sample(nonCache: 10 * Self.mib), settings) == 2 * Self.gib)
        #expect(BalloonPolicy.target(Self.sample(nonCache: 12 * Self.gib), settings) == settings.vmSize)
    }

    @Test func busyNodeGivesBackMemory() {
        // A busy 10 GiB kind node: anon 5.5 GiB, kernel 0.3, file 1.93 (shmem 0.16, mapped 0.69).
        let settings = Self.node()
        let s = BalloonSample(
            usage: 7915 * Self.mib, file: 1976 * Self.mib, inactiveFile: 460 * Self.mib,
            shmem: 164 * Self.mib, fileMapped: 707 * Self.mib)
        let target = BalloonPolicy.target(s, settings)
        #expect(target < 8 * Self.gib)
        #expect(target > 7 * Self.gib)
    }

    private func gibs(_ n: UInt64) -> UInt64 { n * Self.gib }
}
