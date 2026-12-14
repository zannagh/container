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

/// Resolves a container's balloon settings from the `[balloon]` config section and its labels.
///
/// Labels (all optional):
/// - `fork.balloon=off|on`: off for this container, or on even when the config turns it off.
/// - `fork.balloon.class=service|node`: which defaults apply. Cluster nodes get `node` without a label.
/// - `fork.balloon.headroom-mib`, `fork.balloon.floor-mib`, `fork.balloon.cache-keep-mib`,
///   `fork.balloon.max-cache-mib`, `fork.balloon.shrink-step-mib`: override one value.
enum BalloonLabels {
    static let switchLabel = "fork.balloon"
    static let classLabel = "fork.balloon.class"
    static let headroomLabel = "fork.balloon.headroom-mib"
    static let floorLabel = "fork.balloon.floor-mib"
    static let cacheKeepLabel = "fork.balloon.cache-keep-mib"
    static let maxCacheLabel = "fork.balloon.max-cache-mib"
    static let shrinkStepLabel = "fork.balloon.shrink-step-mib"

    static func balloonClass(labels: [String: String]) -> BalloonClass {
        if let value = labels[classLabel]?.lowercased(), let explicit = BalloonClass(rawValue: value) {
            return explicit
        }
        if labels[ResourceLabelKeys.plugin] == ResourcePluginValues.cluster {
            return .node
        }
        return .service
    }

    /// Settings for one container, or nil when the controller is off for it.
    static func settings(
        config: BalloonConfig,
        labels: [String: String],
        vmSize: UInt64,
        vzMinimum: UInt64
    ) -> BalloonSettings? {
        let toggle = labels[switchLabel]?.lowercased()
        if toggle == "off" || toggle == "false" {
            return nil
        }
        if !config.enabled && toggle != "on" && toggle != "true" {
            return nil
        }
        let mib = BalloonSettings.mib
        let isNode = balloonClass(labels: labels) == .node
        func value(_ label: String, _ service: UInt64, _ node: UInt64) -> UInt64 {
            if let raw = labels[label], let parsed = UInt64(raw) {
                return parsed
            }
            return isNode ? node : service
        }
        let headroom = value(headroomLabel, config.headroomMiB, config.nodeHeadroomMiB) * mib
        let floorMiB = value(floorLabel, config.floorMiB, config.nodeFloorMiB)
        let floor = min(vmSize, max(vzMinimum, floorMiB * mib))
        let cacheKeep = value(cacheKeepLabel, config.cacheKeepMiB, config.cacheKeepMiB) * mib
        let maxCache = value(maxCacheLabel, config.maxCacheMiB, config.maxCacheMiB) * mib
        let shrinkStep = value(shrinkStepLabel, config.shrinkStepMiB, config.nodeShrinkStepMiB) * mib
        let seconds = max(1, config.intervalSeconds)
        var settings = BalloonSettings(
            vmSize: vmSize,
            floor: floor,
            headroom: headroom,
            cacheKeep: cacheKeep,
            maxCache: maxCache,
            shrinkStep: shrinkStep,
            interval: .seconds(seconds)
        )
        settings.workingSetMargin = isNode ? BalloonSettings.nodeWorkingSetMargin : nil
        settings.refaultBudgetPages = isNode ? config.nodeRefaultBudgetMiB * mib / BalloonPressure.pageSize : 0
        if isNode, config.nodeFixedTargetMiB > 0 {
            settings.fixedTarget = min(vmSize, max(vzMinimum, config.nodeFixedTargetMiB * mib))
        }
        return settings
    }
}
