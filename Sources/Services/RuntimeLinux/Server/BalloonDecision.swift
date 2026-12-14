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

/// What one tick asks the controller to do, in this order: reclaim, compact, set the target.
struct BalloonDecision: Sendable, Equatable {
    enum Reason: String, Sendable {
        case none
        case grow
        /// Sustained direct reclaim the controller did not cause: deflate in proportion.
        case burst
        /// Sustained page cache refaults: the guest re-reads its file working set. Deflate in proportion.
        case refault
        /// Idle refaults above the node's budget: one budget step.
        case budget
        case hold
        case shrink
        case trim
    }

    var reclaimBytes: UInt64? = nil
    var compact = false
    var target: UInt64? = nil
    var reason: Reason

    static let none = BalloonDecision(reason: .none)
}
