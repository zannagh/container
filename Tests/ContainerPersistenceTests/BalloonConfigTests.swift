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

import ContainerTestSupport
import Foundation
import SystemPackage
import Testing

@testable import ContainerPersistence

struct BalloonConfigTests {
    @Test func defaultsWithoutSection() async throws {
        try await TemporaryStorage.withTempDir { tempDir in
            let file = tempDir.appending("empty.toml")
            try "[dns]\ndomain = \"test\"\n".write(to: URL(filePath: file.string), atomically: true, encoding: .utf8)
            let config: ContainerSystemConfig = try await ConfigurationLoader.load(configurationFiles: [file])
            #expect(config.balloon.enabled)
            #expect(config.balloon.intervalSeconds == 2)
            #expect(config.balloon.headroomMiB == 256)
            #expect(config.balloon.nodeHeadroomMiB == 1024)
            #expect(config.balloon.floorMiB == 0)
            #expect(config.balloon.nodeFloorMiB == 2048)
            #expect(config.balloon.cacheKeepMiB == 256)
            #expect(config.balloon.maxCacheMiB == 1024)
            #expect(config.balloon.shrinkStepMiB == 0)
            #expect(config.balloon.nodeShrinkStepMiB == 512)
            #expect(config.balloon.nodeRefaultBudgetMiB == 96)
            #expect(config.balloon.nodeFixedTargetMiB == 0)
        }
    }

    @Test func sectionOverridesKeys() async throws {
        try await TemporaryStorage.withTempDir { tempDir in
            let toml = """
                [balloon]
                enabled = false
                intervalSeconds = 3
                headroomMiB = 384
                nodeHeadroomMiB = 1536
                nodeFloorMiB = 3072
                cacheKeepMiB = 128
                nodeRefaultBudgetMiB = 128
                nodeFixedTargetMiB = 9216
                """
            let file = tempDir.appending("balloon.toml")
            try toml.write(to: URL(filePath: file.string), atomically: true, encoding: .utf8)
            let config: ContainerSystemConfig = try await ConfigurationLoader.load(configurationFiles: [file])
            #expect(!config.balloon.enabled)
            #expect(config.balloon.intervalSeconds == 3)
            #expect(config.balloon.headroomMiB == 384)
            #expect(config.balloon.nodeHeadroomMiB == 1536)
            #expect(config.balloon.nodeFloorMiB == 3072)
            #expect(config.balloon.cacheKeepMiB == 128)
            #expect(config.balloon.maxCacheMiB == 1024)
            #expect(config.balloon.nodeRefaultBudgetMiB == 128)
            #expect(config.balloon.nodeFixedTargetMiB == 9216)
        }
    }
}
