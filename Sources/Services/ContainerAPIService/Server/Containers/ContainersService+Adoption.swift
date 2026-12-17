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

import ContainerPlugin
import ContainerResource
import ContainerRuntimeClient
import ContainerizationError
import Foundation
import Logging

/// Taking over runtime helpers that outlived an API server restart.
///
/// The API server keeps the running state of each container only in memory, while each
/// container's runtime helper is a launchd service of its own that keeps running when the API
/// server restarts. Probing only reads launchd state and talks to a helper whose process is
/// already running; it never registers, starts, stops or boots out a helper. The only bootout
/// left at boot is the old reaping of a container removed on exit, now limited to containers
/// whose workload is known to be gone.
extension ContainersService {
    /// How long a running helper may take to answer each request of a probe.
    static let helperProbeTimeout = Duration.seconds(5)

    /// Set to `0` in the API server's environment to skip the takeover and keep the old behaviour.
    static let adoptAtBootEnvironmentName = "CONTAINER_ADOPT_AT_BOOT"

    /// Takes over containers whose helper still runs their workload, reaps containers removed on
    /// exit whose workload is gone, and schedules restarts by restart policy for all others.
    /// Call once, before serving requests.
    public func adoptRunningHelpers() async {
        let enabled = ProcessInfo.processInfo.environment[Self.adoptAtBootEnvironmentName] != "0"
        if !enabled {
            log.info("takeover of running runtime helpers is turned off", metadata: ["env": "\(Self.adoptAtBootEnvironmentName)"])
        }

        for id in containers.keys.sorted() {
            guard liveHelpersAtBoot.contains(id), let config = containers[id]?.snapshot.configuration else {
                exitQueueContinuation.yield(id)
                continue
            }
            // Probe outside the lock: a helper that does not answer must not hold up other containers.
            let probe: (RuntimeHelperProbe, RuntimeClient?, SandboxSnapshot?)
            if enabled {
                probe = await Self.probeHelper(configuration: config, log: log)
            } else {
                probe = (RuntimeHelperProbe(pid: nil, status: nil), nil, nil)
            }
            if await adopt(id: id, probe: probe) {
                continue
            }
            if await reapIfRemovedOnExit(id: id, probe: probe.0) {
                continue
            }
            exitQueueContinuation.yield(id)
        }
        liveHelpersAtBoot = []
    }

    /// Registers the container as running when the probe found its workload running.
    private func adopt(id: String, probe: (RuntimeHelperProbe, RuntimeClient?, SandboxSnapshot?)) async -> Bool {
        let (helper, client, snapshot) = probe
        guard helper.adoptable, let client, let snapshot, let pid = helper.pid else {
            if helper.pid != nil {
                log.warning(
                    "runtime helper is running but not taken over, container stays stopped",
                    metadata: ["id": "\(id)", "pid": "\(helper.pid ?? -1)", "status": "\(helper.status?.rawValue ?? "no answer")"])
            }
            return false
        }
        do {
            try await lock.withLock(logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
                var state = try await self.getContainerState(id: id, context: context)
                let log = self.log
                try await self.exitMonitor.registerProcess(id: id, onExit: self.handleContainerExit)
                try await self.exitMonitor.track(id: id) {
                    let code = try await client.wait(id)
                    log.info("taken-over container finished in exit monitor", metadata: ["id": "\(id)", "rc": "\(code)"])
                    return code
                }
                state.client = client
                state.snapshot.status = .running
                state.snapshot.networks = snapshot.networks
                state.snapshot.startedDate = Self.processStartDate(pid: pid)
                await self.setContainerState(id, state, context: context)
            }
            log.info("took over running container", metadata: ["id": "\(id)", "pid": "\(pid)"])
            return true
        } catch {
            await exitMonitor.stopTracking(id: id)
            log.error("failed to take over running container, it stays stopped", metadata: ["id": "\(id)", "error": "\(error)"])
            return false
        }
    }

    /// The reaping `loadAtBoot` did for containers removed on exit, for those it deferred because a
    /// helper might still run. Only when the probe shows no workload.
    private func reapIfRemovedOnExit(id: String, probe: RuntimeHelperProbe) async -> Bool {
        let path = containerRoot.appendingPathComponent(id)
        let options: ContainerCreateOptions? = try? ContainerResource.Bundle(path: path).load(filename: "options.json")
        guard options?.autoRemove ?? false, probe.reapable else {
            return false
        }
        log.info("reap auto-remove container", metadata: ["id": "\(id)", "pid": "\(probe.pid ?? -1)"])
        do {
            try await lock.withLock(logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
                try await self.cleanUp(id: id, context: context)
            }
            return true
        } catch {
            log.warning("failed to reap auto-remove container", metadata: ["id": "\(id)", "error": "\(error)"])
            return false
        }
    }

    /// Throws instead of letting an action reach a helper that still runs a workload.
    func refuseIfHelperIsLive(configuration: ContainerConfiguration, action: String) async throws {
        let (probe, _, _) = await Self.probeHelper(configuration: configuration, log: log)
        guard probe.blocksStart else {
            return
        }
        let label = Self.fullLaunchdServiceLabel(runtimeName: configuration.runtimeHandler, instanceId: configuration.id)
        throw ContainerizationError(
            .invalidState,
            message: """
                container \(configuration.id) still has a running runtime helper (pid \(probe.pid ?? -1), \
                status \(probe.status?.rawValue ?? "no answer")) that the API server did not take over; \
                \(action) would stop that VM. Restart the container API server to take the container \
                over as running, or run `launchctl bootout \(label)` to stop the VM on purpose.
                """
        )
    }

    /// What launchd says about the container's helper process. Never contacts the helper.
    static func readHelperProcess(configuration: ContainerConfiguration, log: Logger) -> RuntimeHelperProbe {
        let label = fullLaunchdServiceLabel(runtimeName: configuration.runtimeHandler, instanceId: configuration.id)
        do {
            return RuntimeHelperProbe(pid: try ServiceManager.runningPID(fullServiceLabel: label), status: nil)
        } catch {
            log.warning("failed to read runtime helper state", metadata: ["id": "\(configuration.id)", "error": "\(error)"])
            return RuntimeHelperProbe(pid: nil, status: nil, launchdUnreadable: true)
        }
    }

    /// Asks a running helper for its state. A helper without a running process is not contacted,
    /// because its mach service would launch it on demand.
    static func probeHelper(
        configuration: ContainerConfiguration,
        log: Logger
    ) async -> (RuntimeHelperProbe, RuntimeClient?, SandboxSnapshot?) {
        var probe = readHelperProcess(configuration: configuration, log: log)
        guard let pid = probe.pid else {
            return (probe, nil, nil)
        }
        do {
            let client = try await RuntimeClient.create(
                id: configuration.id,
                runtime: configuration.runtimeHandler,
                timeout: helperProbeTimeout
            )
            let snapshot = try await client.state(timeout: helperProbeTimeout)
            probe.status = snapshot.status
            return (probe, client, snapshot)
        } catch {
            log.warning("running runtime helper did not answer", metadata: ["id": "\(configuration.id)", "pid": "\(pid)", "error": "\(error)"])
            return (probe, nil, nil)
        }
    }

    /// When the helper process started, which is when the container was last bootstrapped.
    static func processStartDate(pid: Int32) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
