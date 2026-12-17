#!/usr/bin/env bash
# Build the pinned socktainer release from source.
#
# Usage: build-socktainer.sh <work dir>
# Leaves the binary in <work dir>/out/socktainer and its license in <work dir>/out/LICENSE.
# The source is checked out at the tag in socktainer.env, and the commit is verified.
# Dependencies come from socktainer's own Package.resolved (--force-resolved-versions).
# Set SOCKTAINER_ALLOW_MISMATCH=1 to build although socktainer's apple/container
# version differs from this fork's Apple release.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/socktainer/socktainer.env
. "$here/socktainer.env"

work="${1:?usage: $0 <work dir>}"
src="$work/src"
out="$work/out"

checkout_source() {
    if [ ! -d "$src/.git" ]; then
        git clone --quiet --depth 1 --branch "v$SOCKTAINER_VERSION" "$SOCKTAINER_REPO" "$src"
    elif [ "$(git -C "$src" rev-parse HEAD)" != "$SOCKTAINER_COMMIT" ]; then
        git -C "$src" fetch --quiet --depth 1 origin "refs/tags/v$SOCKTAINER_VERSION:refs/tags/v$SOCKTAINER_VERSION"
        git -C "$src" checkout --quiet --detach "v$SOCKTAINER_VERSION"
    fi
    local head
    head="$(git -C "$src" rev-parse HEAD)"
    if [ "$head" != "$SOCKTAINER_COMMIT" ]; then
        echo "error: socktainer v$SOCKTAINER_VERSION is $head, expected $SOCKTAINER_COMMIT" >&2
        return 1
    fi
}

# The Apple release this fork is based on: the newer of the newest x.y.z tag in its
# history and the version part of RELEASE_VERSION (v1.8.0-z0 gives 1.8.0). Either
# alone can lag: Apple's tags are not always mirrored here, and between fork tags
# git describe may name the previous one.
fork_apple_version() {
    {
        git tag --merged HEAD | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || true
        echo "${RELEASE_VERSION:-}" | sed -nE 's/^v?([0-9]+\.[0-9]+\.[0-9]+).*/\1/p'
    } | sort -V | tail -1
}

check_container_version() {
    local wanted fork
    wanted="$(jq -r '.pins[] | select(.identity == "container") | .state.version' "$src/Package.resolved")"
    fork="$(fork_apple_version)"
    if [ "$wanted" = "$fork" ]; then
        echo "socktainer $SOCKTAINER_VERSION is built for container $wanted, as this fork"
        return 0
    fi
    echo "error: socktainer $SOCKTAINER_VERSION is built for container $wanted, this fork is based on ${fork:-an unknown release}." >&2
    echo "       socktainer will refuse to run against it. Pick a socktainer release for $fork in scripts/socktainer/socktainer.env." >&2
    [ "${SOCKTAINER_ALLOW_MISMATCH:-}" = "1" ]
}

build() {
    local bin_dir
    (
        cd "$src"
        export BUILD_VERSION="$SOCKTAINER_VERSION"
        export BUILD_GIT_COMMIT="${SOCKTAINER_COMMIT:0:7}"
        BUILD_TIME="$(git log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ)"
        export BUILD_TIME TZ=UTC
        /usr/bin/swift build -c release --product socktainer --force-resolved-versions
    )
    bin_dir="$(cd "$src" && /usr/bin/swift build -c release --show-bin-path)"
    mkdir -p "$out"
    install -m 0755 "$bin_dir/socktainer" "$out/socktainer"
    install -m 0644 "$src/LICENSE" "$out/LICENSE"
    "$out/socktainer" --version
}

checkout_source
check_container_version
build
