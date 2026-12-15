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

/// The `[balloon]` section of config.toml: defaults for the memory balloon controller
/// that returns unused guest memory to macOS.
///
/// Two classes of VM get separate defaults: plain containers (`service`) and
/// Kubernetes nodes (`node`, set by `container cluster`). Container labels override
/// these per container; see `docs/smart-balloon.md`.
final public class BalloonConfig: Codable, Sendable {
    public static let defaultEnabled = false
    public static let defaultIntervalSeconds = 2
    public static let defaultHeadroomMiB: UInt64 = 256
    public static let defaultNodeHeadroomMiB: UInt64 = 1024
    /// 0 means the smallest size Virtualization.framework allows.
    public static let defaultFloorMiB: UInt64 = 0
    public static let defaultNodeFloorMiB: UInt64 = 2048
    public static let defaultCacheKeepMiB: UInt64 = 256
    public static let defaultMaxCacheMiB: UInt64 = 1024
    /// 0 means no cap on how much one shrink step may take.
    public static let defaultShrinkStepMiB: UInt64 = 0
    public static let defaultNodeShrinkStepMiB: UInt64 = 512
    /// Idle page cache refaults per controller tick a node accepts as the price of its size.
    public static let defaultNodeRefaultBudgetMiB: UInt64 = 96
    /// 0 means the controller sizes nodes; see `nodeFixedTargetMiB`.
    public static let defaultNodeFixedTargetMiB: UInt64 = 0

    /// Turns the controller off for every container when false.
    public let enabled: Bool
    /// Seconds between two controller ticks.
    public let intervalSeconds: Int
    /// Free memory left to a plain container's guest above what it uses.
    public let headroomMiB: UInt64
    /// Free memory left to a Kubernetes node's guest above what it uses.
    public let nodeHeadroomMiB: UInt64
    /// Smallest balloon target for a plain container.
    public let floorMiB: UInt64
    /// Smallest balloon target for a Kubernetes node.
    public let nodeFloorMiB: UInt64
    /// Page cache always left to the guest.
    public let cacheKeepMiB: UInt64
    /// Upper bound of the page cache allowance, however much of the cache is mapped.
    public let maxCacheMiB: UInt64
    /// Largest single shrink step for a plain container (0: no cap).
    public let shrinkStepMiB: UInt64
    /// Largest single shrink step for a Kubernetes node (0: no cap).
    public let nodeShrinkStepMiB: UInt64
    /// Idle refaults per tick (MiB, mean over 2 minutes) a Kubernetes node accepts before it
    /// grows; 0 turns the budget off (the z4 refault baseline rules).
    public let nodeRefaultBudgetMiB: UInt64
    /// Test only: pins every Kubernetes node's balloon to this target (MiB) once and never moves
    /// it, so a run can measure a fixed size. 0 (the default) lets the controller size nodes.
    public let nodeFixedTargetMiB: UInt64

    public init(
        enabled: Bool = defaultEnabled,
        intervalSeconds: Int = defaultIntervalSeconds,
        headroomMiB: UInt64 = defaultHeadroomMiB,
        nodeHeadroomMiB: UInt64 = defaultNodeHeadroomMiB,
        floorMiB: UInt64 = defaultFloorMiB,
        nodeFloorMiB: UInt64 = defaultNodeFloorMiB,
        cacheKeepMiB: UInt64 = defaultCacheKeepMiB,
        maxCacheMiB: UInt64 = defaultMaxCacheMiB,
        shrinkStepMiB: UInt64 = defaultShrinkStepMiB,
        nodeShrinkStepMiB: UInt64 = defaultNodeShrinkStepMiB,
        nodeRefaultBudgetMiB: UInt64 = defaultNodeRefaultBudgetMiB,
        nodeFixedTargetMiB: UInt64 = defaultNodeFixedTargetMiB
    ) {
        self.enabled = enabled
        self.intervalSeconds = intervalSeconds
        self.headroomMiB = headroomMiB
        self.nodeHeadroomMiB = nodeHeadroomMiB
        self.floorMiB = floorMiB
        self.nodeFloorMiB = nodeFloorMiB
        self.cacheKeepMiB = cacheKeepMiB
        self.maxCacheMiB = maxCacheMiB
        self.shrinkStepMiB = shrinkStepMiB
        self.nodeShrinkStepMiB = nodeShrinkStepMiB
        self.nodeRefaultBudgetMiB = nodeRefaultBudgetMiB
        self.nodeFixedTargetMiB = nodeFixedTargetMiB
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? Self.defaultEnabled
        self.intervalSeconds = try c.decodeIfPresent(Int.self, forKey: .intervalSeconds) ?? Self.defaultIntervalSeconds
        self.headroomMiB = try Self.mib(c, .headroomMiB) ?? Self.defaultHeadroomMiB
        self.nodeHeadroomMiB = try Self.mib(c, .nodeHeadroomMiB) ?? Self.defaultNodeHeadroomMiB
        self.floorMiB = try Self.mib(c, .floorMiB) ?? Self.defaultFloorMiB
        self.nodeFloorMiB = try Self.mib(c, .nodeFloorMiB) ?? Self.defaultNodeFloorMiB
        self.cacheKeepMiB = try Self.mib(c, .cacheKeepMiB) ?? Self.defaultCacheKeepMiB
        self.maxCacheMiB = try Self.mib(c, .maxCacheMiB) ?? Self.defaultMaxCacheMiB
        self.shrinkStepMiB = try Self.mib(c, .shrinkStepMiB) ?? Self.defaultShrinkStepMiB
        self.nodeShrinkStepMiB = try Self.mib(c, .nodeShrinkStepMiB) ?? Self.defaultNodeShrinkStepMiB
        self.nodeRefaultBudgetMiB = try Self.mib(c, .nodeRefaultBudgetMiB) ?? Self.defaultNodeRefaultBudgetMiB
        self.nodeFixedTargetMiB = try Self.mib(c, .nodeFixedTargetMiB) ?? Self.defaultNodeFixedTargetMiB
    }

    /// The config decoder reads integers as `Int`; negative values count as 0.
    private static func mib(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> UInt64? {
        guard let value = try c.decodeIfPresent(Int.self, forKey: key) else {
            return nil
        }
        return UInt64(max(0, value))
    }
}
