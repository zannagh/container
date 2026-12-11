# zannagh/container

A maintained fork of [apple/container](https://github.com/apple/container). The `zannagh/main` branch is Apple's latest release plus a short, ordered series of patches. Apple's own branches are not touched here.

## What the patches are

- Restart policy (`--restart`), from apple/container#1258, rebased onto the release.
- A smart memory balloon that returns unused guest memory, including surplus page cache, to macOS. It needs the balloon device from [zannagh/containerization](https://github.com/zannagh/containerization) (apple/containerization#1000), which this fork depends on. On by default on macOS 27 and later; tune it with the `[balloon]` config section or per container with `fork.balloon.*` labels (`fork.balloon=off` turns it off). `container cluster` nodes get larger node defaults. See [docs/smart-balloon.md](docs/smart-balloon.md).

Releases are tagged `v<apple-version>-z<n>`, for example `v1.7.1-z0`. Each release pairs one tag here with one tag of the containerization fork.

## Build

You need a Mac with Apple silicon and a current Xcode. `make container` builds, `make test` runs the unit tests, and the unsigned installer package ends up in `bin/<configuration>/container-installer-unsigned.pkg`. The cluster-shim binary comes from CI; see `.github/workflows/zannagh-ci.yml`, or build it with `make -C cluster-shim` as upstream describes in BUILDING.md.

## Install next to Homebrew's container

Homebrew installs under `/opt/homebrew`. Install the fork into its own prefix instead of `/usr/local`:

```sh
tmp="$(mktemp -d)"
xar -xf container-installer-unsigned.pkg -C "$tmp"
mkdir -p "$HOME/.local/zannagh-container"
(cd "$HOME/.local/zannagh-container" && pax -rz -f "$tmp/Payload")
```

Then run `"$HOME/.local/zannagh-container/bin/container" system start`. The package is ad-hoc signed, so macOS may ask once to allow the binaries.

Both installs use the same service names and data folder, so run only one at a time:

```sh
"$HOME/.local/zannagh-container/bin/container" system stop    # leave the fork
container system start                                         # back to Homebrew's container
```

To remove the fork, stop it and delete `$HOME/.local/zannagh-container`.
