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

import ContainerPersistence
import ContainerResource
import Testing

@testable import ContainerRuntimeLinuxServer

struct BalloonLabelsTests {
    let mib = BalloonPolicyTests.mib
    let gib = BalloonPolicyTests.gib
    var vmSize: UInt64 { 10 * gib + 128 * mib }
    var minimum: UInt64 { 128 * mib }

    func settings(_ labels: [String: String], config: BalloonConfig = BalloonConfig(enabled: true)) -> BalloonSettings? {
        BalloonLabels.settings(config: config, labels: labels, vmSize: vmSize, vzMinimum: minimum)
    }

    @Test func serviceDefaults() throws {
        let s = try #require(settings([:]))
        #expect(s.headroom == 256 * mib)
        #expect(s.floor == minimum)
        #expect(s.cacheKeep == 256 * mib)
        #expect(s.maxCache == gib)
        #expect(s.shrinkStep == 0)
        #expect(s.vmSize == vmSize)
        #expect(s.interval == .seconds(2))
    }

    @Test func clusterNodesGetNodeDefaultsWithoutClassLabel() throws {
        let s = try #require(settings([ResourceLabelKeys.plugin: ResourcePluginValues.cluster]))
        #expect(s.headroom == gib)
        #expect(s.floor == 2 * gib)
        #expect(s.shrinkStep == 512 * mib)
    }

    @Test func nodesGetTheRefaultBudgetFromTheConfig() throws {
        let node = [BalloonLabels.classLabel: "node"]
        #expect(try #require(settings(node)).refaultBudgetPages == 96 * mib / 4096)
        #expect(try #require(settings([:])).refaultBudgetPages == 0)
        let config = BalloonConfig(enabled: true, nodeRefaultBudgetMiB: 128)
        #expect(try #require(settings(node, config: config)).refaultBudgetPages == 128 * mib / 4096)
        #expect(try #require(settings(node, config: BalloonConfig(enabled: true, nodeRefaultBudgetMiB: 0))).refaultBudgetPages == 0)
    }

    @Test func fixedTargetPinsNodesOnlyWithinTheVM() throws {
        let node = [BalloonLabels.classLabel: "node"]
        #expect(try #require(settings(node)).fixedTarget == nil)
        let config = BalloonConfig(enabled: true, nodeFixedTargetMiB: 9216)
        #expect(try #require(settings(node, config: config)).fixedTarget == 9216 * mib)
        #expect(try #require(settings([:], config: config)).fixedTarget == nil)
        let tooLarge = BalloonConfig(enabled: true, nodeFixedTargetMiB: 20000)
        #expect(try #require(settings(node, config: tooLarge)).fixedTarget == vmSize)
    }

    @Test func classLabelSelectsNodeDefaults() throws {
        let s = try #require(settings([BalloonLabels.classLabel: "node"]))
        #expect(s.headroom == gib)
        #expect(BalloonLabels.balloonClass(labels: [BalloonLabels.classLabel: "service"]) == .service)
        #expect(BalloonLabels.balloonClass(labels: [BalloonLabels.classLabel: "bogus"]) == .service)
    }

    @Test func labelsOverrideValues() throws {
        let labels = [
            BalloonLabels.classLabel: "node",
            BalloonLabels.headroomLabel: "512",
            BalloonLabels.floorLabel: "4096",
            BalloonLabels.cacheKeepLabel: "128",
            BalloonLabels.maxCacheLabel: "2048",
            BalloonLabels.shrinkStepLabel: "256",
        ]
        let s = try #require(settings(labels))
        #expect(s.headroom == 512 * mib)
        #expect(s.floor == 4 * gib)
        #expect(s.cacheKeep == 128 * mib)
        #expect(s.maxCache == 2 * gib)
        #expect(s.shrinkStep == 256 * mib)
    }

    @Test func unparsableLabelFallsBackToDefault() throws {
        let s = try #require(settings([BalloonLabels.headroomLabel: "lots"]))
        #expect(s.headroom == 256 * mib)
    }

    @Test func offLabelTurnsItOff() {
        #expect(settings([BalloonLabels.switchLabel: "off"]) == nil)
        #expect(settings([BalloonLabels.switchLabel: "OFF"]) == nil)
        #expect(settings([BalloonLabels.switchLabel: "false"]) == nil)
    }

    @Test func configTurnsItOffUnlessLabelTurnsItOn() {
        let off = BalloonConfig(enabled: false)
        #expect(settings([:], config: off) == nil)
        #expect(settings([BalloonLabels.switchLabel: "on"], config: off) != nil)
    }

    @Test func offByDefaultUnlessLabelTurnsItOn() {
        #expect(settings([:], config: BalloonConfig()) == nil)
        #expect(settings([BalloonLabels.classLabel: "node"], config: BalloonConfig()) == nil)
        #expect(settings([BalloonLabels.switchLabel: "on"], config: BalloonConfig()) != nil)
    }

    @Test func configSetsNodeDefaults() throws {
        let config = BalloonConfig(enabled: true, intervalSeconds: 5, nodeHeadroomMiB: 1536, nodeFloorMiB: 3072)
        let s = try #require(settings([BalloonLabels.classLabel: "node"], config: config))
        #expect(s.headroom == 1536 * mib)
        #expect(s.floor == 3 * gib)
        #expect(s.interval == .seconds(5))
    }

    @Test func floorStaysWithinMinimumAndVMSize() throws {
        let low = try #require(settings([BalloonLabels.floorLabel: "1"]))
        #expect(low.floor == minimum)
        let high = try #require(settings([BalloonLabels.floorLabel: "999999"]))
        #expect(high.floor == vmSize)
    }
}
