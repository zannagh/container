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

@testable import ContainerVersion

struct ForkVersionTests {
    /// How the Orchard app (2.8.0) reads the version of the API server: a part that is not a
    /// whole number makes the version unknown, and features gated on a version disappear.
    private func isContainerVersion(_ version: String?, atLeast minimum: [Int]) -> Bool {
        guard let version else { return false }
        let parts = version.split(separator: ".").map { Int($0) }
        guard parts.count >= 2, !parts.contains(nil) else { return false }
        let numbers = parts.compactMap { $0 }
        return !numbers.lexicographicallyPrecedes(minimum)
    }

    @Test func builtVersionIsPlain() {
        #expect(isContainerVersion(ReleaseVersion.version(), atLeast: [0, 0, 0]))
    }

    @Test func versionSchemePassesVersionGates() {
        #expect(!isContainerVersion("1.7.1-z7", atLeast: [1, 6, 1]))
        #expect(isContainerVersion("1.7.1108", atLeast: [1, 6, 1]))
        #expect(isContainerVersion("1.7.1108", atLeast: [1, 7, 1]))
        #expect(!isContainerVersion("1.7.1108", atLeast: [1, 8]))
        #expect(isContainerVersion("1.8.1001", atLeast: [1, 8]))
    }

    @Test func forkIsNamedApartFromTheVersion() {
        #expect(ReleaseVersion.fork().hasPrefix("zannagh/container "))
        let line = ReleaseVersion.singleLine(appName: "container CLI")
        #expect(line.hasPrefix("container CLI version \(ReleaseVersion.version()) (build: "))
        #expect(line.hasSuffix(", fork: \(ReleaseVersion.fork()))"))
    }
}
