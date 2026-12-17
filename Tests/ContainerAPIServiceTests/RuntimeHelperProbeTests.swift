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
import Testing

@testable import ContainerAPIService

struct RuntimeHelperProbeTests {
    @Test
    func runningHelperThatReportsRunningIsAdopted() {
        let probe = RuntimeHelperProbe(pid: 4242, status: .running)
        #expect(probe.adoptable)
        #expect(probe.blocksStart)
        #expect(!probe.reapable)
    }

    @Test
    func noRunningHelperKeepsTheOldBehaviour() {
        let probe = RuntimeHelperProbe(pid: nil, status: nil)
        #expect(!probe.adoptable)
        #expect(!probe.blocksStart)
        #expect(probe.reapable)
    }

    @Test
    func helperWithoutWorkloadIsNotAdoptedAndDoesNotBlockStart() {
        let probe = RuntimeHelperProbe(pid: 4242, status: .stopped)
        #expect(!probe.adoptable)
        #expect(!probe.blocksStart)
        #expect(probe.reapable)
    }

    @Test
    func silentOrStoppingHelperIsNotAdoptedButBlocksStart() {
        for status in [nil, RuntimeStatus.stopping, .unknown] {
            let probe = RuntimeHelperProbe(pid: 4242, status: status)
            #expect(!probe.adoptable)
            #expect(probe.blocksStart)
            #expect(!probe.reapable)
        }
    }

    @Test
    func unreadableLaunchdNeverReaps() {
        let probe = RuntimeHelperProbe(pid: nil, status: nil, launchdUnreadable: true)
        #expect(!probe.adoptable)
        #expect(!probe.reapable)
    }
}
