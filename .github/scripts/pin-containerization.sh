#!/usr/bin/env bash
# Keep the containerization dependency on the zannagh/containerization fork.
#
# Package.swift names Apple's containerization version (scVersion) and the fork tag
# built on top of it (scForkVersion). When an upstream merge moves scVersion, this
# script looks for a fork tag for the new version, updates scForkVersion and points
# the containerization entry in Package.resolved at the fork. It commits the change.
#
# Exit codes: 0 pin is current (or was updated), 3 the fork has no tag for scVersion yet.
set -euo pipefail

FORK_URL="${FORK_URL:-https://github.com/zannagh/containerization.git}"

swift_constant() {
    sed -nE "s/^let $1 = \"([^\"]+)\"/\1/p" Package.swift
}

# Prints the newest fork tag v<version>-z<n> (or <version>-z<n>), if any.
newest_fork_tag() {
    local pattern="^v?${1//./\\.}-z[0-9]+\$"
    git ls-remote --tags --refs "$FORK_URL" \
        | awk '{ sub("refs/tags/", "", $2); print $2 }' \
        | grep -E "$pattern" | sort -V | tail -1 || true
}

# Prints the commit a fork tag points at (peeled, for annotated tags).
tag_commit() {
    git ls-remote --tags "$FORK_URL" \
        | awk -v ref="refs/tags/$1" '$2 == ref "^{}" { peeled = $1 } $2 == ref { direct = $1 }
            END { print (peeled != "" ? peeled : direct) }'
}

update_resolved() {
    local version="$1" revision="$2" tmp
    tmp="$(mktemp)"
    jq --arg url "$FORK_URL" --arg version "$version" --arg revision "$revision" '
        (.pins[] | select(.identity == "containerization")) |= (
            .location = $url | .state = { revision: $revision, version: $version }
        )' Package.resolved | sed -E 's/^( *"[^"]*"): /\1 : /' > "$tmp"
    # SwiftPM writes "key" : value; keep that so the diff shows only the pin.
    mv "$tmp" Package.resolved
}

main() {
    local sc fork version tag commit
    sc="$(swift_constant scVersion)"
    fork="$(swift_constant scForkVersion)"
    if [ -z "$sc" ] || [ -z "$fork" ]; then
        echo "::error::Package.swift has no scVersion or scForkVersion" >&2
        return 1
    fi
    version="$fork"
    if [ "${fork%-z*}" != "$sc" ]; then
        tag="$(newest_fork_tag "$sc")"
        if [ -z "$tag" ]; then
            echo "zannagh/containerization has no tag for containerization $sc yet (pinned: $fork)"
            return 3
        fi
        version="${tag#v}"
        sed -i.orig -E "s/^let scForkVersion = \"[^\"]+\"/let scForkVersion = \"$version\"/" Package.swift
        rm Package.swift.orig
    fi
    commit="$(tag_commit "v$version")"
    [ -n "$commit" ] || commit="$(tag_commit "$version")"
    if [ -z "$commit" ]; then
        echo "::error::Cannot find fork tag $version in $FORK_URL" >&2
        return 1
    fi
    update_resolved "$version" "$commit"
    if ! git diff --quiet -- Package.swift Package.resolved; then
        git add Package.swift Package.resolved
        git commit -q -m "Pin the containerization fork at $version"
        echo "Pinned the containerization fork at $version"
    fi
}

main "$@"
