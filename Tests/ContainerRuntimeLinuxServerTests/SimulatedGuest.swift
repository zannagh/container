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

@testable import ContainerRuntimeLinuxServer

/// A coarse model of a Linux guest under the balloon, one `tick()` per controller interval.
///
/// - The guest has `kernel` bytes outside the container cgroup, `anon` it cannot drop, and
///   page cache `file`, of which `hot` is re-read all the time.
/// - Inflating the balloon moves at most `inflateRate` per tick and takes page cache in the
///   allocation path: direct reclaim. Deflating is immediate.
/// - `memory.reclaim` drops page cache and counts as direct reclaim, as on kernels without
///   a separate proactive counter.
/// - When the hot cache does not fit, the workload re-reads the missing part every tick
///   (`workingset_refault_file`) and it is dropped again: real pressure (thrash). kswapd drops
///   up to `kswapd` of it per tick in the background; only the rest is direct reclaim.
///   With the default 0 all of it is direct reclaim.
/// - Hot cache that a trim dropped is read again the next tick: refaults.
/// - Otherwise the cache grows by `refill` per tick into free memory (kswapd, not direct).
/// - When `anon` grows (a test may change it between ticks) and the cache no longer fits,
///   the allocation takes cold cache in its own path: direct reclaim, although nothing is short.
///
/// Like the published guest agent, it reports neither `shmem` nor `file_mapped`, and with
/// `reportsActiveFile` off not `active_file` either (Apple's vminit 0.54.0).
struct SimulatedGuest {
    static let page: UInt64 = 4096

    var kernel: UInt64
    var anon: UInt64
    var hot: UInt64
    var file: UInt64
    var size: UInt64
    var target: UInt64
    var minFree: UInt64 = 64 << 20
    var inflateRate: UInt64 = 256 << 20
    var refill: UInt64 = 8 << 20
    var steal: UInt64 = 0
    var refault: UInt64 = 0
    var kswapd: UInt64 = 0
    var reportsActiveFile = true

    init(vmSize: UInt64, kernel: UInt64, anon: UInt64, hot: UInt64, file: UInt64) {
        self.kernel = kernel
        self.anon = anon
        self.hot = hot
        self.file = file
        self.size = vmSize
        self.target = vmSize
    }

    /// What the guest agent reports for the container cgroup.
    var sample: BalloonSample {
        let active = min(file, hot)
        return BalloonSample(
            usage: anon + file,
            file: file,
            inactiveFile: file - active,
            activeFile: reportsActiveFile ? active : 0,
            pgstealDirect: steal,
            refaultFile: refault
        )
    }

    mutating func reclaim(_ bytes: UInt64) {
        let dropped = min(bytes, file)
        file -= dropped
        steal += dropped / Self.page
    }

    /// One interval: the balloon driver moves toward the target, then the workload runs.
    /// Returns true when the hot cache did not fit.
    @discardableResult
    mutating func tick() -> Bool {
        if size > target {
            let next = max(target, size - inflateRate)
            let used = kernel + anon + file
            let limit = next - minFree
            if used > limit {
                let freed = min(used - limit, file)
                file -= freed
                steal += freed / Self.page
            }
            size = next
        } else if size < target {
            size = target
        }
        let room = size - minFree - kernel - anon
        if hot > room {
            let short = hot - room
            refault += short / Self.page
            steal += (short - min(short, kswapd)) / Self.page
            file = room
            return true
        }
        if file > room {
            steal += (file - room) / Self.page
            file = room
        }
        if file < hot {
            refault += (hot - file) / Self.page
        }
        file = min(room, max(file, hot) + refill)
        return false
    }
}
