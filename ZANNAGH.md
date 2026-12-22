# zannagh/container

A maintained fork of [apple/container](https://github.com/apple/container). The `zannagh/main` branch is Apple's latest release with this fork's patches on top. Apple's releases are merged in, so the patches stay as their own commits: `git log --no-merges <apple-tag>..zannagh/main` lists them. Apple's own branches are not touched here.

## What the patches are

- Restart policy (`--restart`), from apple/container#1258, rebased onto the release.
- A smart memory balloon that returns unused guest memory, including surplus page cache, to macOS. It needs the balloon device from [zannagh/containerization](https://github.com/zannagh/containerization) (apple/containerization#1000), which this fork depends on. On by default on macOS 27 and later; tune it with the `[balloon]` config section or per container with `fork.balloon.*` labels (`fork.balloon=off` turns it off). `container cluster` nodes get larger node defaults. See [docs/smart-balloon.md](docs/smart-balloon.md).

Each release pairs one tag here with one tag of the containerization fork.

## Versions

The fork's version is a plain `X.Y.N`, because clients such as the Orchard app compare versions as whole numbers separated by dots and treat anything else as unknown. `X.Y` is Apple's, and `N = 1000 + 100 × (Apple's patch) + (build of this fork)`:

| Apple's release | Build of this fork | Version | Tag |
| --- | --- | --- | --- |
| 1.7.1 | 8 | 1.7.1108 | `v1.7.1108` |
| 1.8.0 | 1 | 1.8.1001 | `v1.8.1001` |

- Builds run from 1 to 99 and start again at 1 on each Apple release. The release workflow refuses any other tag.
- The 1000 keeps the fork's versions apart from Apple's: without it, the first build on 1.8.0 would be 1.8.1.
- Tags start with `v`; Apple's tags, which the upstream sync looks for, do not.
- A version gate for a later patch of the same minor release (at least 1.7.2, say) is passed by a fork build on 1.7.1. Gates on `X.Y`, or on a patch Apple's release has reached, are right.

The version alone does not tell this fork from Apple's container. A separate field does: `container --version` ends with `fork: zannagh/container 1.7.1-z8` (Apple's release and the fork's build), and `container system version` and `container system status` have it as `fork`. Apple's builds have no such field.

Up to `v1.7.1-z7`, tags were `v<apple-version>-z<n>` and that was also the reported version. The containerization fork keeps such tags.

## Staying current with Apple

The `Upstream sync` workflow (`.github/workflows/zannagh-sync.yml`) runs every night and on demand. When Apple publishes a release that `zannagh/main` does not contain, it merges the release on a `sync/<version>` branch and opens a pull request:

- The merge applies cleanly: CI runs on the pull request, and when it passes, `Upstream sync: land` (`.github/workflows/zannagh-sync-land.yml`) fast-forwards `zannagh/main` to the tested commit. Convert the pull request to a draft to stop that. A new fork release still needs its own tag (see [Versions](#versions)).
- The merge has conflicts: the pull request is a draft titled `[needs human]` and lists the files; its description says how to resolve.
- Apple moved to a containerization version that the containerization fork has no tag for yet: same, until that tag exists. `.github/scripts/pin-containerization.sh` updates the pin once it does.
- CI fails: the pull request is marked `[needs human]` and stays open.

A pull request marked `[needs human]` or opened as a draft never lands on its own: merge it yourself with a merge commit (not squash) once CI passes.

A `sync/<version>` branch is created once. Delete it (and close its pull request) to have the workflow try that release again. To merge something other than the newest release, start the workflow by hand with an upstream tag or branch.

Both workflows need the repository secret `UPSTREAM_SYNC_TOKEN`: a fine-grained token for this repository with Contents, Pull requests and Workflows (read and write). The default token may not push changes to `.github/workflows`, which Apple's releases contain, and pull requests it opens start no CI.

Builds between releases report the version of the last release, and the `fork` field counts the commits since (`1.7.1-z8+3`). After a merge of a newer Apple release the version has build 0 (1.8.1000) until the first release on it. That needs Apple's tag in the clone (`git fetch --tags https://github.com/apple/container.git`, which CI does too); without it the previous base is used. `scripts/fork-version.sh` works all of this out from the tags.

## Release

Push the tag, for example `v1.7.1108`, on a commit of `zannagh/main` whose CI passed. The `Release` workflow checks the tag and that the pinned socktainer supports this Apple release, builds, tests and creates the GitHub release with its assets. Do not create the release by hand: the workflow stops when one exists for the tag.

## Build

You need a Mac with Apple silicon and a current Xcode. `make container` builds, `make test` runs the unit tests, and the unsigned installer package ends up in `bin/<configuration>/container-installer-unsigned.pkg`. The cluster-shim binary comes from CI; see `.github/workflows/zannagh-ci.yml`, or build it with `make -C cluster-shim` as upstream describes in BUILDING.md.

## Install next to Homebrew's container

Each release has `container-zannagh-<version>.pkg` and `SHA256SUMS`. The package has its own identifier (`me.zannagh.container-installer`) and prefix (`/opt/zannagh/container`), so it never touches Homebrew's install or Apple's package receipt. The CLI is `/opt/zannagh/container/bin/container`; `container --version` shows the version and the fork release.

```sh
shasum -a 256 -c SHA256SUMS
sudo installer -pkg container-zannagh-1.7.1108.pkg -target /
```

Both installs use the same launchd service names and data folder (`~/Library/Application Support/com.apple.container`), so run only one at a time:

```sh
container system stop                                  # stop Homebrew's container
/opt/zannagh/container/bin/container system start      # start the fork

/opt/zannagh/container/bin/container system stop       # leave the fork
container system start                                 # back to Homebrew's container
```

The package is unsigned and its binaries are ad-hoc signed. To remove the fork, stop it and run `sudo /opt/zannagh/container/bin/uninstall-container.sh -k` (`-d` also deletes the shared data folder).

## Docker API (socktainer)

Release packages include [socktainer](https://github.com/socktainer/socktainer) (Apache-2.0; license in `share/doc/socktainer/LICENSE`), which serves a Docker-compatible API on top of the fork. It is built from source at the release pinned in `scripts/socktainer/socktainer.env`. socktainer only runs against the container version it was built for, so the build stops when that pin and the fork's Apple release differ; move the pin together with an Apple update. Debug builds skip it unless `WITH_SOCKTAINER=true`.

Run it as a launchd agent for your user:

```sh
/opt/zannagh/container/bin/socktainer-service install    # agent me.zannagh.socktainer + Docker context "socktainer"
docker --context socktainer ps
/opt/zannagh/container/bin/socktainer-service status
/opt/zannagh/container/bin/socktainer-service uninstall
```

The agent puts the fork's `bin` first on its `PATH`, so it talks to the fork's services. Its socket is `<state>/.socktainer/container.sock`, where `<state>` is `<prefix>/var/run/socktainer` when the prefix is writable (as with Homebrew) and `~/.local/state/zannagh-container/socktainer` otherwise. Stop Homebrew's socktainer first (`brew services stop socktainer`): two of them would both act on the same containers, and `install` refuses while it is loaded.
