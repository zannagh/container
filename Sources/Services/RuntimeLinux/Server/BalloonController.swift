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

import Containerization
import Foundation
import Logging
import Virtualization

/// Returns freed guest memory to macOS by sizing the VM's memory balloon
/// from the container's working set (needs the balloon device in the zannagh/containerization fork).
///
/// On by default. Container labels:
/// - `fork.balloon=off` turns it off for that container.
/// - `fork.balloon.headroom-mib=<n>` sets the free memory left to the guest (default 256).
struct BalloonController: Sendable {
    static let offLabel = "fork.balloon"
    static let headroomLabel = "fork.balloon.headroom-mib"

    let container: LinuxContainer
    let headroom: UInt64
    let log: Logger
    let interval: Duration = .seconds(2)
    let shrinkTicks = 3

    /// Returns a controller unless the labels turn it off.
    static func make(container: LinuxContainer, labels: [String: String], log: Logger) -> BalloonController? {
        if labels[offLabel]?.lowercased() == "off" {
            return nil
        }
        let mib = UInt64(labels[headroomLabel] ?? "") ?? 256
        return BalloonController(container: container, headroom: mib << 20, log: log)
    }

    func run() async {
        guard let vm = try? await container.withVirtualMachineInstance({ $0 }) as? VZVirtualMachineInstance else {
            log.info("balloon: no VZ instance, controller off")
            return
        }
        let mib: UInt64 = 1 << 20
        let vmSize = (container.vm.memoryInBytes + mib - 1) / mib * mib
        let minimum = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        var current = vmSize
        var lowerSince = 0
        log.info("balloon: start", metadata: ["vmMiB": "\(vmSize / mib)", "headroomMiB": "\(headroom / mib)"])
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: interval)
            } catch {
                break
            }
            guard let mem = try? await container.statistics(categories: .memory).memory else {
                continue
            }
            let working = mem.usageBytes > mem.inactiveFile ? mem.usageBytes - mem.inactiveFile : mem.usageBytes
            let wanted = working + headroom + VMResources.guestMemoryOverhead
            let target = min(vmSize, max(minimum, (wanted + mib - 1) / mib * mib))
            if target > current {
                lowerSince = 0
            } else if current - target > 64 * mib {
                lowerSince += 1
                if lowerSince < shrinkTicks {
                    continue
                }
            } else {
                continue
            }
            do {
                try await vm.setTargetVirtualMachineMemory(size: target)
                log.info(
                    "balloon: target",
                    metadata: ["workingMiB": "\(working / mib)", "fromMiB": "\(current / mib)", "toMiB": "\(target / mib)"])
                current = target
                lowerSince = 0
            } catch {
                log.warning("balloon: set target failed", metadata: ["error": "\(error)"])
            }
        }
    }
}
