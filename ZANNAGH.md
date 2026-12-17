# zannagh/container

A maintained fork of [apple/container](https://github.com/apple/container). The `zannagh/main` branch is Apple's latest release plus a short, ordered series of patches. Apple's own branches are not touched here.

## What the patches are

- Restart policy (`--restart`), from apple/container#1258, rebased onto the release.
- A smart memory balloon that returns unused guest memory, including surplus page cache, to macOS. It needs the balloon device from [zannagh/containerization](https://github.com/zannagh/containerization) (apple/containerization#1000), which this fork depends on. On by default on macOS 27 and later; tune it with the `[balloon]` config section or per container with `fork.balloon.*` labels (`fork.balloon=off` turns it off). `container cluster` nodes get larger node defaults. See [docs/smart-balloon.md](docs/smart-balloon.md).

Releases are tagged `v<apple-version>-z<n>`, for example `v1.7.1-z0`. Each release pairs one tag here with one tag of the containerization fork.

## Build

You need a Mac with Apple silicon and a current Xcode. `make container` builds, `make test` runs the unit tests, and the unsigned installer package ends up in `bin/<configuration>/container-installer-unsigned.pkg`. The cluster-shim binary comes from CI; see `.github/workflows/zannagh-ci.yml`, or build it with `make -C cluster-shim` as upstream describes in BUILDING.md.

## Install next to Homebrew's container

Each release has `container-zannagh-<version>.pkg` and `SHA256SUMS`. The package has its own identifier (`me.zannagh.container-installer`) and prefix (`/opt/zannagh/container`), so it never touches Homebrew's install or Apple's package receipt. The CLI is `/opt/zannagh/container/bin/container`; `container --version` shows the fork version, for example `1.7.1-z1`.

```sh
shasum -a 256 -c SHA256SUMS
sudo installer -pkg container-zannagh-1.7.1-z1.pkg -target /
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
