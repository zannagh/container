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
import Virtualization

extension BalloonController {
    /// Ticks between two `balloon: fixed` lines (30 s at the default interval).
    static let fixedLogTicks = 15

    /// Test only (`nodeFixedTargetMiB`): sets `target` once, never moves it, and every
    /// `fixedLogTicks` logs the guest's memory and its page cache refault rate.
    func runFixed(vm: VZVirtualMachineInstance, target: UInt64) async {
        let mib = BalloonSettings.mib
        var applied = false
        var failures = 0
        var lastRefault: UInt64?
        var window: (start: UInt64, ticks: Int)?
        log.info("balloon: fixed start", metadata: ["targetMiB": "\(target / mib)", "vmMiB": "\(settings.vmSize / mib)"])
        while !Task.isCancelled && failures < settings.maxFailures {
            do {
                try await Task.sleep(for: settings.interval)
            } catch {
                break
            }
            if !applied {
                do {
                    try await vm.setTargetVirtualMachineMemory(size: target)
                    applied = true
                } catch {
                    failures += 1
                    log.warning("balloon: set target failed", metadata: ["error": "\(error)", "toMiB": "\(target / mib)"])
                    continue
                }
            }
            guard let mem = try? await container.statistics(categories: .memory).memory else {
                continue
            }
            let sample = Self.sample(mem)
            if window == nil || lastRefault.map({ sample.refaultFile < $0 }) == true {
                window = (sample.refaultFile, 0)
            }
            lastRefault = sample.refaultFile
            window?.ticks += 1
            guard let current = window, current.ticks > Self.fixedLogTicks else {
                continue
            }
            let seconds = Double(current.ticks - 1) * Double(settings.interval.components.seconds)
            let refaulted = Double((sample.refaultFile - current.start) * BalloonPressure.pageSize) / Double(mib)
            log.info(
                "balloon: fixed",
                metadata: [
                    "targetMiB": "\(target / mib)", "usageMiB": "\(sample.usage / mib)", "fileMiB": "\(sample.file / mib)",
                    "refaultMiBPerSecond": "\(String(format: "%.1f", refaulted / max(1, seconds)))",
                    "pgstealDirect": "\(sample.pgstealDirect)", "refaultFile": "\(sample.refaultFile)",
                ])
            window = (sample.refaultFile, 1)
        }
    }
}
