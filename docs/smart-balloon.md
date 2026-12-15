# Smart memory balloon

The fork attaches a virtio memory balloon to every Linux VM and runs a controller in the runtime helper that sizes it. macOS gets back guest memory the container does not need, including free memory the guest once touched and page cache beyond what the container actively maps.

Needs macOS 27 or later; on older releases the controller stays off.

**The controller is off by default (since 1.7.1-z6).** Turn it on in `~/.config/container/config.toml`, then restart the services (`container system stop`, `container system start`):

```toml
[balloon]
enabled = true
```

A single container can opt in with the label `fork.balloon=on` and out with `fork.balloon=off`. See [Known issue](#known-issue-idle-grow-on-kubernetes-nodes) before using it on a Kubernetes node.

## How the target is computed

Every tick (2 s by default) the controller reads the container's cgroup memory and sets the balloon target to:

```
target = (usage - file cache)              anon, kernel, sockets
       + shmem                             tmpfs and shm cannot be dropped without swap
       + clamp(mapped cache, cacheKeep, maxCache)
       + headroom
       + 128 MiB guest kernel overhead
```

clamped between the floor and the VM size, rounded up to 1 MiB.

- **Page cache above the allowance does not count.** Shrinking the balloon makes the guest drop it. Re-reads from the VM disk are cheap, so file refaults are ignored.
- **Grow at once** when the target rises.
- **Deflate for sustained pressure only.** Direct reclaim in the guest (`pgsteal_direct`) means it is short of memory, but the controller's own actions cause it too: `memory.reclaim` counts as direct reclaim, and inflating the balloon makes the guest reclaim page cache in the allocation path. So every reclaim and shrink is charged as the controller's own for 20 s, and only direct reclaim beyond that counts. The balloon deflates when more than 10 MiB per tick went on 3 of the last 5 ticks, the current one included.
- **Deflate in proportion, capped.** The deflate is twice the memory stolen in that window, at least 128 MiB and at most 512 MiB, and deflates are at least 10 s apart.
- **Hold after a deflate**: no shrink and no trim for 60 s. The hold doubles for each deflate of the same episode that follows the previous one within 10 minutes, up to 15 minutes. A deflate never shortens a running hold.
- **Learn what the formula misses.** The formula cannot see all of the guest's idle working set: kernel memory outside the container cgroup, and shmem while the guest agent reports none. A deflate opens an episode. Once the guest goes 30 s without pressure, the episode closes: the streak (and with it the hold doubling) ends, and what the VM then holds above the computed target becomes the *correction*, added to every later target (it grows by at most what that episode's deflates added). The target therefore still follows usage up and down.
- **Pressure at a proven level must persist.** Once a correction was learned, short bursts of direct reclaim at that level are the guest dropping cold cache for an allocation, not a shortage. The next deflate needs pressure on 10 of the last 20 ticks.
- **Probe the correction down.** Every 30 minutes after the last deflate the correction is halved (at least by 128 MiB). If that was too low, one deflate brings it back. Bursts of pressure that do not lead to a deflate do not delay the probes.
- **Shrink after the lower target held for 3 ticks.** Before shrinking, the controller asks the guest to reclaim page cache (`memory.reclaim` on the container cgroup) and to compact memory, then sets the target. Kubernetes nodes shrink by at most 512 MiB per step; near the target the step halves, down to 128 MiB.
- Every 5th steady tick it trims page cache above the allowance, at most a quarter of the cache per step and, when the agent reports the LRU lists, no more than the inactive file cache. Trimming active cache would make the guest read it again, and that would pass as the controller's own reclaim.
- After 3 failed target changes in a row the controller turns itself off for that container.

The guest agent of the published `vminit` image does not report `shmem` and `file_mapped` yet. Until it does, shmem counts as zero (the headroom absorbs it) and the mapped part of the cache is estimated as half the active file cache.

## Defaults and the `[balloon]` config section

| Key | Plain containers | Key | Kubernetes nodes |
|---|---|---|---|
| `headroomMiB` | 256 | `nodeHeadroomMiB` | 1024 |
| `floorMiB` | 0 (the VM minimum) | `nodeFloorMiB` | 2048 |
| `shrinkStepMiB` | 0 (no cap) | `nodeShrinkStepMiB` | 512 |
| | | `nodeRefaultBudgetMiB` | 96 (MiB per tick; 0: z4 refault rules) |
| | | `nodeFixedTargetMiB` | 0 (test only; see below) |
| `cacheKeepMiB` | 256 | | same |
| `maxCacheMiB` | 1024 | | same |
| `intervalSeconds` | 2 | | same |
| `enabled` | false (opt in) | | same |

Set them in `~/.config/container/config.toml`, then restart the services (`container system stop`, `container system start`); the services read a copy made at start:

```toml
[balloon]
nodeHeadroomMiB = 1536
headroomMiB = 384
```

`enabled = true` turns the controller on for every container that does not carry `fork.balloon=off`. Without it the controller is off, except for containers that carry `fork.balloon=on`.

### Node refault budget

On a k3s node the page cache refault rate (`workingset_refault_file`) falls smoothly with the room the balloon leaves. No size below the full VM makes it 0 (see [balloon-replay.md](balloon-replay.md)). `nodeRefaultBudgetMiB` sets the price a node pays for its size: the refaults per tick, as a mean over 2 minutes, that it accepts.

- **At 3/4 of the budget** the node stops shrinking, trimming and probing.
- **Below 1/2** it gives back 128 MiB of room per 2 minutes.
- **Above the budget** it grows by 256 MiB and keeps the room.
- **Refaults no size removes** (four steps lowered them by less than an eighth) become a baseline. Never during bring-up.

| Budget (MiB/tick) | Replay idle size | Idle refaults |
|---|---|---|
| 128 | about z4's (9.0 GiB) | ~39 MiB/s |
| 96 (default) | ~9.4 GiB | ~29 MiB/s |
| 64 | ~10 GiB | ~19 MiB/s |

### Fixed target (test only)

`nodeFixedTargetMiB = <n>` pins every Kubernetes node's balloon to n MiB (clamped to the VM), set once and never moved. It is for measuring what a fixed size costs. Every 30 s the runtime helper logs:

```
balloon: fixed [targetMiB=…] [usageMiB=…] [fileMiB=…] [refaultMiBPerSecond=…]
```

Remove the key to let the controller size nodes again.

## Per-container labels

Labels override the config for one container:

| Label | Meaning |
|---|---|
| `fork.balloon=off` | no controller for this container (`on` turns it on when the config turns it off) |
| `fork.balloon.class=node` or `service` | which defaults apply |
| `fork.balloon.headroom-mib=<n>` | headroom |
| `fork.balloon.floor-mib=<n>` | floor |
| `fork.balloon.cache-keep-mib=<n>` | smallest page cache allowance |
| `fork.balloon.max-cache-mib=<n>` | largest page cache allowance |
| `fork.balloon.shrink-step-mib=<n>` | largest shrink step (0: no cap) |

```sh
container run -d -m 4g -l fork.balloon.headroom-mib=512 my-image
```

`container cluster` cannot pass labels. Its nodes carry `fork.balloon.class=node` and get the `node*` defaults from the config.

## Watching it

The runtime helper logs every target change with its reason (`grow`, `burst` for a pressure deflate, `shrink`), the sizes it used, the allowance and the correction, and a `balloon: correction` line whenever the correction is learned or probed down:

```sh
container system logs --follow | grep balloon
```

The memory macOS charges for a VM is its physical footprint: `footprint <pid of the VM process>`, or the Memory column in Activity Monitor. RSS is not meaningful for Virtualization.framework VMs.

## Known issue: idle grow on Kubernetes nodes

Measured on the 41-app LDP node (`--cpus 10 --memory 10g`, VM 10368 MiB) with the controller on:

- At idle the footprint stayed at the full VM (10.15 GiB), the same as with the balloon off, so the controller saved no memory there.
- The correction rose from 1024 to 2710 MiB and the target grew in about 70 steps to the full VM size. Those steps followed the guest's idle refaults, which ran at roughly 12 to 60 MiB/s; the balloon off shows the same order of magnitude.
- Once the target sat at the full VM size the controller logged nothing more for 85 minutes. It still ran; it only logs when the target or the correction changes.

Fixed VM sizes with the balloon off (VM at 9.0 GiB) ran all 41 apps without an OOM kill. Until the controller is fixed, plain containers are the better fit for it; on Kubernetes nodes prefer a fixed `--memory` size.
