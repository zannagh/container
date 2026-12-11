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

struct BalloonStateMachineTests {
    let mib = BalloonPolicyTests.mib
    let gib = BalloonPolicyTests.gib

    @Test func shrinksOnlyAfterThreeTicksWithReclaimAndCompaction() {
        let settings = BalloonPolicyTests.service()
        let state = BalloonState(vmSize: settings.vmSize)
        let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 1200 * mib, mapped: 40 * mib)
        let (decisions, end) = BalloonPolicyTests.run(s, ticks: 3, state: state, settings: settings)
        #expect(decisions[0] == .none)
        #expect(decisions[1] == .none)
        #expect(decisions[2].reason == .shrink)
        #expect(decisions[2].target == 940 * mib)
        #expect(decisions[2].compact)
        // Reclaim a quarter of the 1200 MiB cache.
        #expect(decisions[2].reclaimBytes == 300 * mib)
        #expect(end.current == 940 * mib)
    }

    @Test func growsAtOnceWhenNonCacheRises() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        let s = BalloonPolicyTests.sample(nonCache: 800 * mib, file: 100 * mib)
        let (decision, _) = BalloonPolicy.step(sample: s, state: state, settings: settings)
        #expect(decision.reason == .grow)
        #expect(decision.target == (800 + 256 + 256 + 128) * mib)
    }

    @Test func fileGrowthAloneDoesNotGrow() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        for file: UInt64 in [100, 600, 1200, 1800] {
            let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: file * mib, mapped: 40 * mib)
            let (decision, next) = BalloonPolicy.step(sample: s, state: state, settings: settings)
            #expect(decision.target == nil)
            state = next
        }
    }

    @Test func smallDifferencesDoNotShrink() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 980 * mib
        let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 100 * mib)
        let (decisions, end) = BalloonPolicyTests.run(s, ticks: 6, state: state, settings: settings)
        #expect(decisions.allSatisfy { $0.target == nil })
        #expect(end.current == 980 * mib)
    }

    @Test func directReclaimGrowsByBurstAndHolds() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        state.lastPgstealDirect = 1000
        let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 1200 * mib, mapped: 40 * mib, steal: 1000 + 2561)
        let (decision, next) = BalloonPolicy.step(sample: s, state: state, settings: settings)
        #expect(decision.reason == .burst)
        #expect(decision.target == (940 + 512) * mib)
        #expect(next.hold == settings.holdTicks)
        let afterBurst = BalloonPolicy.applied(decision.target!, ok: true, to: next, settings: settings)

        // No shrink and no trim while holding, although the target is lower.
        let quiet = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 1200 * mib, mapped: 40 * mib, steal: 1000 + 2561)
        let (held, heldState) = BalloonPolicyTests.run(quiet, ticks: settings.holdTicks - 1, state: afterBurst, settings: settings)
        #expect(held.allSatisfy { $0.target == nil && $0.reclaimBytes == nil })
        #expect(heldState.current == 1452 * mib)

        // After the hold the usual three-tick shrink applies.
        let (later, laterState) = BalloonPolicyTests.run(quiet, ticks: 4, state: heldState, settings: settings)
        #expect(later.contains { $0.reason == .shrink })
        #expect(laterState.current == 940 * mib)
    }

    @Test func smallDirectReclaimIsIgnored() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        state.lastPgstealDirect = 1000
        let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 1200 * mib, mapped: 40 * mib, steal: 1000 + 100)
        let (decision, next) = BalloonPolicy.step(sample: s, state: state, settings: settings)
        #expect(decision.reason != .burst)
        #expect(next.hold == 0)
    }

    @Test func burstNeverExceedsVMSize() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = settings.vmSize - 100 * mib
        state.lastPgstealDirect = 0
        let s = BalloonPolicyTests.sample(nonCache: 300 * mib, steal: 10_000)
        let (decision, _) = BalloonPolicy.step(sample: s, state: state, settings: settings)
        #expect(decision.target == settings.vmSize)
    }

    @Test func nodeShrinksInCappedSteps() {
        let settings = BalloonPolicyTests.node()
        let state = BalloonState(vmSize: settings.vmSize)
        let s = BalloonPolicyTests.sample(nonCache: 3 * gib, file: 2 * gib, mapped: 300 * mib)
        let target = BalloonPolicy.target(s, settings)
        let (decisions, end) = BalloonPolicyTests.run(s, ticks: 3, state: state, settings: settings)
        #expect(decisions[2].target == settings.vmSize - 512 * mib)
        let (_, later) = BalloonPolicyTests.run(s, ticks: 60, state: end, settings: settings)
        #expect(later.current == target)
    }

    @Test func trimsCacheEveryFifthTickWhenSteady() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 1200 * mib, mapped: 40 * mib)
        let (decisions, _) = BalloonPolicyTests.run(s, ticks: 10, state: state, settings: settings)
        let trims = decisions.enumerated().filter { $0.element.reason == .trim }.map { $0.offset + 1 }
        #expect(trims == [5, 10])
        #expect(decisions[4].target == nil)
    }

    @Test func noTrimWhenCacheFitsAllowance() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state.current = 940 * mib
        let s = BalloonPolicyTests.sample(nonCache: 300 * mib, file: 200 * mib)
        let (decisions, _) = BalloonPolicyTests.run(s, ticks: 10, state: state, settings: settings)
        #expect(decisions.allSatisfy { $0.reclaimBytes == nil })
    }

    @Test func turnsOffAfterThreeFailuresInARow() {
        let settings = BalloonPolicyTests.service()
        var state = BalloonState(vmSize: settings.vmSize)
        state = BalloonPolicy.applied(gib, ok: false, to: state, settings: settings)
        state = BalloonPolicy.applied(gib, ok: false, to: state, settings: settings)
        state = BalloonPolicy.applied(gib, ok: true, to: state, settings: settings)
        #expect(!state.disabled)
        #expect(state.current == gib)
        for _ in 0..<3 {
            state = BalloonPolicy.applied(512 * mib, ok: false, to: state, settings: settings)
        }
        #expect(state.disabled)
        #expect(state.current == gib)
        let s = BalloonPolicyTests.sample(nonCache: 100 * mib)
        let (decision, _) = BalloonPolicy.step(sample: s, state: state, settings: settings)
        #expect(decision == .none)
    }

    @Test func failedShrinkKeepsCurrent() {
        let settings = BalloonPolicyTests.service()
        let state = BalloonState(vmSize: settings.vmSize)
        let next = BalloonPolicy.applied(940 * mib, ok: false, to: state, settings: settings)
        #expect(next.current == settings.vmSize)
        #expect(next.failures == 1)
    }
}
