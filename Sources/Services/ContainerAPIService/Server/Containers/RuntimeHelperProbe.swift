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

import ContainerResource

/// What the API server learned about a container's runtime helper without starting,
/// stopping or booting it out.
struct RuntimeHelperProbe: Sendable, Equatable {
    /// The helper's pid, or nil when its launchd service is not loaded or has no running process.
    var pid: Int32?
    /// The status the helper reported, or nil when it was not asked or did not answer.
    var status: RuntimeStatus?

    /// The helper runs the container's workload, so the API server can take it over as running.
    var adoptable: Bool {
        pid != nil && status == .running
    }

    /// Starting the container again would hit a helper that still holds a VM, or one that did
    /// not say whether it does. That start would fail and boot the helper out with its VM.
    var blocksStart: Bool {
        pid != nil && status != .stopped
    }
}
