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
/// server restarts. Everything here only reads launchd state and talks to a helper that is
/// already running; it never registers, starts, stops or boots out a helper.
extension ContainersService {
    /// How long a helper may take to answer while the API server boots or a start is checked.
    static let helperProbeTimeout = Duration.seconds(10)

    /// Set to `0` in the API server's environment to skip adoption and keep the old behaviour.
    static let adoptAtBootEnvironmentName = "CONTAINER_ADOPT_AT_BOOT"

    /// Registers containers whose helper still runs their workload as running, then schedules
    /// restarts by restart policy for all others. Call once, before serving requests.
    public func adoptRunningHelpers() async {
        let enabled = ProcessInfo.processInfo.environment[Self.adoptAtBootEnvironmentName] != "0"
        if !enabled {
            log.info("adoption of running runtime helpers is turned off", metadata: ["env": "\(Self.adoptAtBootEnvironmentName)"])
        }

        for id in containers.keys.sorted() {
            var adopted = false
            if enabled, liveHelpersAtBoot.contains(id) {
                adopted = await adopt(id: id)
            }
            if !adopted {
                exitQueueContinuation.yield(id)
            }
        }
        liveHelpersAtBoot = []
    }

    /// Takes over one container whose helper was running at boot. Returns whether it is now running.
    private func adopt(id: String) async -> Bool {
        do {
            return try await lock.withLock(logMetadata: ["acquirer": "\(#function)", "id": "\(id)"]) { context in
                var state = try await self.getContainerState(id: id, context: context)
                let config = state.snapshot.configuration
                let (probe, client, snapshot) = await Self.probeHelper(configuration: config, log: self.log)
                guard probe.adoptable, let client, let snapshot else {
                    self.log.warning(
                        "runtime helper is running but not adoptable, container stays stopped",
                        metadata: ["id": "\(id)", "pid": "\(probe.pid.map(String.init) ?? "none")", "status": "\(probe.status?.rawValue ?? "no answer")"])
                    return false
                }

                let log = self.log
                try await self.exitMonitor.registerProcess(id: id, onExit: self.handleContainerExit)
                try await self.exitMonitor.track(id: id) {
                    let code = try await client.wait(id)
                    log.info("adopted container finished in exit monitor", metadata: ["id": "\(id)", "rc": "\(code)"])
                    return code
                }

                state.client = client
                state.snapshot.status = .running
                state.snapshot.networks = snapshot.networks
                state.snapshot.startedDate = Self.bootDate(of: id, root: self.containerRoot)
                await self.setContainerState(id, state, context: context)
                self.log.info("adopted running container", metadata: ["id": "\(id)", "pid": "\(probe.pid ?? -1)"])
                return true
            }
        } catch {
            await exitMonitor.stopTracking(id: id)
            log.error("failed to adopt running container, it stays stopped", metadata: ["id": "\(id)", "error": "\(error)"])
            return false
        }
    }

    /// Throws instead of letting a start reach a helper that still holds a VM.
    func refuseStartIfHelperIsLive(configuration: ContainerConfiguration) async throws {
        let (probe, _, _) = await Self.probeHelper(configuration: configuration, log: log)
        guard probe.blocksStart else {
            return
        }
        let label = Self.fullLaunchdServiceLabel(runtimeName: configuration.runtimeHandler, instanceId: configuration.id)
        throw ContainerizationError(
            .invalidState,
            message: """
                container \(configuration.id) still has a running runtime helper (pid \(probe.pid ?? -1), \
                status \(probe.status?.rawValue ?? "no answer")); starting it again would stop that VM. \
                Restart the container API server to take the container over as running, \
                or run `launchctl bootout \(label)` to stop the VM on purpose.
                """
        )
    }

    /// The pid of the container's running helper, or nil. Errors count as no running helper,
    /// which leaves the container as stopped, as before adoption existed.
    static func runningHelperPID(configuration: ContainerConfiguration, log: Logger) -> Int32? {
        let label = fullLaunchdServiceLabel(runtimeName: configuration.runtimeHandler, instanceId: configuration.id)
        do {
            return try ServiceManager.runningPID(fullServiceLabel: label)
        } catch {
            log.warning("failed to read runtime helper state", metadata: ["id": "\(configuration.id)", "error": "\(error)"])
            return nil
        }
    }

    /// Asks a running helper for its state. Never starts a helper: without a running process
    /// the helper is not contacted, because its mach service would launch it on demand.
    static func probeHelper(
        configuration: ContainerConfiguration,
        log: Logger
    ) async -> (RuntimeHelperProbe, RuntimeClient?, SandboxSnapshot?) {
        guard let pid = runningHelperPID(configuration: configuration, log: log) else {
            return (RuntimeHelperProbe(pid: nil, status: nil), nil, nil)
        }
        do {
            let client = try await RuntimeClient.create(
                id: configuration.id,
                runtime: configuration.runtimeHandler,
                timeout: helperProbeTimeout
            )
            let snapshot = try await client.state(timeout: helperProbeTimeout)
            return (RuntimeHelperProbe(pid: pid, status: snapshot.status), client, snapshot)
        } catch {
            log.warning("running runtime helper did not answer", metadata: ["id": "\(configuration.id)", "pid": "\(pid)", "error": "\(error)"])
            return (RuntimeHelperProbe(pid: pid, status: nil), nil, nil)
        }
    }

    /// When the helper booted the VM: the boot log is created at bootstrap.
    private static func bootDate(of id: String, root: URL) -> Date? {
        let bundle = ContainerResource.Bundle(path: root.appendingPathComponent(id))
        let attributes = try? FileManager.default.attributesOfItem(atPath: bundle.bootlog.path)
        return attributes?[.creationDate] as? Date
    }
}
