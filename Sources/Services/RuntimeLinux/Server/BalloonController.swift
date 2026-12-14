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
import Containerization
import Foundation
import Logging
import Virtualization

/// Returns unused guest memory to macOS by driving the VM's memory balloon
/// (needs the balloon device from the zannagh/containerization fork).
///
/// A thin loop around `BalloonPolicy`: every tick it reads the container's cgroup memory,
/// asks the policy what to do, and carries it out through the guest agent
/// (`memory.reclaim`, `vm.compact_memory`) and `setTargetVirtualMachineMemory`.
/// Settings come from the `[balloon]` config section and the container's labels
/// (see `BalloonLabels`).
actor BalloonController {
    let container: LinuxContainer
    let settings: BalloonSettings
    let log: Logger
    private var agent: Vminitd?

    init(container: LinuxContainer, settings: BalloonSettings, log: Logger) {
        self.container = container
        self.settings = settings
        self.log = log
    }

    /// Returns a controller unless the config, the labels or the macOS version turn it off.
    static func make(
        container: LinuxContainer,
        labels: [String: String],
        config: BalloonConfig,
        log: Logger
    ) -> BalloonController? {
        // Balloon pages are only handed back to macOS reliably from macOS 27 on.
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) else {
            log.info("balloon: needs macOS 27 or later, controller off")
            return nil
        }
        let mib = BalloonSettings.mib
        let vmSize = (container.vm.memoryInBytes + mib - 1) / mib * mib
        let minimum = VZVirtualMachineConfiguration.minimumAllowedMemorySize
        guard let settings = BalloonLabels.settings(config: config, labels: labels, vmSize: vmSize, vzMinimum: minimum) else {
            log.info("balloon: off by config or label")
            return nil
        }
        return BalloonController(container: container, settings: settings, log: log)
    }

    func run() async {
        guard let vm = try? await container.withVirtualMachineInstance({ $0 }) as? VZVirtualMachineInstance else {
            log.info("balloon: no VZ instance, controller off")
            return
        }
        if let fixed = settings.fixedTarget {
            await runFixed(vm: vm, target: fixed)
            return
        }
        let mib = BalloonSettings.mib
        let reclaimPath = "/sys/fs/cgroup/container/\(container.id)/memory.reclaim"
        var state = BalloonState(vmSize: settings.vmSize)
        log.info(
            "balloon: start",
            metadata: [
                "vmMiB": "\(settings.vmSize / mib)", "floorMiB": "\(settings.floor / mib)",
                "headroomMiB": "\(settings.headroom / mib)", "cacheKeepMiB": "\(settings.cacheKeep / mib)",
            ])
        while !Task.isCancelled && !state.disabled {
            do {
                try await Task.sleep(for: settings.interval)
            } catch {
                break
            }
            guard let mem = try? await container.statistics(categories: .memory).memory else {
                continue
            }
            let sample = Self.sample(mem)
            let (decision, next) = BalloonPolicy.step(sample: sample, state: state, settings: settings)
            if next.correction != state.correction {
                log.info(
                    "balloon: correction",
                    metadata: [
                        "fromMiB": "\(state.correction / mib)", "toMiB": "\(next.correction / mib)",
                        "currentMiB": "\(next.current / mib)", "quietTicks": "\(next.sincePressure)",
                        "probeFailures": "\(next.probeFailures)",
                    ])
            }
            state = next
            state = await carryOut(decision, sample: sample, state: state, vm: vm, reclaimPath: reclaimPath)
        }
        if state.disabled {
            log.warning("balloon: too many failed target changes, controller off")
        }
        await dropAgent()
    }

    static func sample(_ mem: ContainerStatistics.MemoryStatistics) -> BalloonSample {
        BalloonSample(
            usage: mem.usageBytes,
            file: mem.cacheBytes,
            inactiveFile: mem.inactiveFile,
            activeFile: mem.activeFile,
            shmem: mem.shmem,
            fileMapped: mem.fileMapped,
            pgstealDirect: mem.pgstealDirect,
            refaultFile: mem.workingsetRefaultFile
        )
    }

    /// Pages per tick as MiB, for the log.
    static func pagesMiB(_ pages: UInt64) -> UInt64 {
        pages * BalloonPressure.pageSize / BalloonSettings.mib
    }

    private func carryOut(
        _ decision: BalloonDecision,
        sample: BalloonSample,
        state: BalloonState,
        vm: VZVirtualMachineInstance,
        reclaimPath: String
    ) async -> BalloonState {
        let mib = BalloonSettings.mib
        if let bytes = decision.reclaimBytes {
            await reclaim(bytes: bytes, path: reclaimPath, vm: vm)
        }
        if decision.compact {
            // Virtualization.framework recommends compacting guest memory before inflating the balloon.
            do {
                try await connectedAgent(vm).sysctl(settings: ["vm.compact_memory": "1"])
            } catch {
                await dropAgent()
                log.debug("balloon: compact failed", metadata: ["error": "\(error)"])
            }
        }
        guard let target = decision.target else {
            return state
        }
        do {
            try await vm.setTargetVirtualMachineMemory(size: target)
            log.info(
                "balloon: target",
                metadata: [
                    "reason": "\(decision.reason.rawValue)", "fromMiB": "\(state.current / mib)", "toMiB": "\(target / mib)",
                    "usageMiB": "\(sample.usage / mib)", "fileMiB": "\(sample.file / mib)",
                    "floorMiB": "\(BalloonPolicy.floor(sample) / mib)",
                    "allowanceMiB": "\(BalloonPolicy.allowance(sample, settings) / mib)",
                    "holdTicks": "\(state.hold)", "deflateStreak": "\(state.deflateStreak)",
                    "correctionMiB": "\(state.correction / mib)",
                    "activeFileMiB": "\(BalloonPolicy.activeEstimate(sample) / mib)",
                    "workingSetFloorMiB": "\(BalloonPolicy.workingSetFloor(sample, settings) / mib)",
                    "refaultMiBPerTick": "\(Self.pagesMiB(state.refaultHistory.last ?? 0))",
                    "refaultBaselineMiBPerTick": "\(Self.pagesMiB(state.refaultBaseline))",
                    "refaultQuietTicks": "\(min(state.sinceRefault, settings.refaultQuietTicks))",
                ])
            return BalloonPolicy.applied(target, ok: true, to: state, settings: settings)
        } catch {
            log.warning("balloon: set target failed", metadata: ["error": "\(error)", "toMiB": "\(target / mib)"])
            return BalloonPolicy.applied(target, ok: false, to: state, settings: settings)
        }
    }

    /// Asks the guest kernel to drop page cache from the container's cgroup.
    private func reclaim(bytes: UInt64, path: String, vm: VZVirtualMachineInstance) async {
        var flags = WriteFileFlags()
        flags.append = true
        do {
            let agent = try await connectedAgent(vm)
            try await agent.writeFile(path: path, data: Data("\(bytes)".utf8), flags: flags, mode: 0)
        } catch {
            // A short reclaim fails with EAGAIN; the next sample shows what went.
            log.debug("balloon: reclaim", metadata: ["askedMiB": "\(bytes / BalloonSettings.mib)", "error": "\(error)"])
        }
    }

    private func connectedAgent(_ vm: VZVirtualMachineInstance) async throws -> Vminitd {
        if let agent {
            return agent
        }
        let dialed = try await vm.dialAgent()
        agent = dialed
        return dialed
    }

    private func dropAgent() async {
        if let agent {
            try? await agent.close()
        }
        agent = nil
    }
}
