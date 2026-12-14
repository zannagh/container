# Smart memory balloon

The fork attaches a virtio memory balloon to every Linux VM and runs a controller in the runtime helper that sizes it. macOS gets back guest memory the container does not need, including free memory the guest once touched and page cache beyond what the container actively maps.

Needs macOS 27 or later; on older releases the controller stays off.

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
- **Hold after a deflate**: no shrink and no trim for 60 s. The hold doubles for each deflate that follows the previous one within 10 minutes, up to 15 minutes. For 30 minutes, shrinks stay at least 128 MiB above the level that ran short.
- **Shrink after the lower target held for 3 ticks.** Before shrinking, the controller asks the guest to reclaim page cache (`memory.reclaim` on the container cgroup) and to compact memory, then sets the target. Kubernetes nodes shrink by at most 512 MiB per step; near the target the step halves, down to 128 MiB.
- Every 5th steady tick it trims page cache above the allowance, at most a quarter of the cache per step.
- After 3 failed target changes in a row the controller turns itself off for that container.

The guest agent of the published `vminit` image does not report `shmem` and `file_mapped` yet. Until it does, shmem counts as zero (the headroom absorbs it) and the mapped part of the cache is estimated as half the active file cache.

## Defaults and the `[balloon]` config section

| Key | Plain containers | Key | Kubernetes nodes |
|---|---|---|---|
| `headroomMiB` | 256 | `nodeHeadroomMiB` | 1024 |
| `floorMiB` | 0 (the VM minimum) | `nodeFloorMiB` | 2048 |
| `shrinkStepMiB` | 0 (no cap) | `nodeShrinkStepMiB` | 512 |
| `cacheKeepMiB` | 256 | | same |
| `maxCacheMiB` | 1024 | | same |
| `intervalSeconds` | 2 | | same |
| `enabled` | true | | same |

Set them in `~/.config/container/config.toml`, then restart the services (`container system stop`, `container system start`); the services read a copy made at start:

```toml
[balloon]
nodeHeadroomMiB = 1536
headroomMiB = 384
```

`enabled = false` turns the controller off for every container that does not carry `fork.balloon=on`.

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

The runtime helper logs every target change with its reason (`grow`, `burst` for a pressure deflate, `shrink`), the sizes it used and the allowance:

```sh
container system logs --follow | grep balloon
```

The memory macOS charges for a VM is its physical footprint: `footprint <pid of the VM process>`, or the Memory column in Activity Monitor. RSS is not meaningful for Virtualization.framework VMs.
