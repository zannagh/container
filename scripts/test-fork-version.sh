#!/usr/bin/env bash
# Tests of fork-version.sh, check-version-output.sh and socktainer/expect-container-version.sh,
# in a throwaway folder.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0

equals() {
    if [ "$2" = "$3" ]; then
        echo "ok: $1"
    else
        echo "FAIL: $1: expected '$2', got '$3'"
        failed=1
    fi
}
refused() {
    local what="$1"
    shift
    if "$@" > /dev/null 2>&1; then
        echo "FAIL: $what"
        failed=1
    else
        echo "ok: $what"
    fi
}
fork() { "$here/fork-version.sh" "$@"; }
all() { echo "$(fork version) $(fork release) $(fork base)"; }
commit() { git commit -q --allow-empty -m "$1"; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
cd "$work"
git init -q -b main repo
cd repo

equals "outside a git checkout" "0.0.0 unreleased " "$(cd "$work" && all 2> /dev/null)"
commit one
equals "no tag at all" "0.0.0 unreleased " "$(all)"
git tag 1.7.1
commit patches
equals "patches on Apple's release, no fork release yet" "1.7.1100 1.7.1-z0+1 1.7.1" "$(all)"
git tag v1.7.1-z7
equals "an older -z tag" "1.7.1107 1.7.1-z7 1.7.1" "$(all)"
refused "an older -z tag is no new release" fork check-tag v1.7.1-z7
commit next
equals "between releases the version stays plain" "1.7.1107 1.7.1-z7+1 1.7.1" "$(all)"
refused "a tag that does not exist here" fork check-tag v1.7.1108

for tag in v1.7.1208 v1.8.1001 v2.0.1001; do
    git tag "$tag"
    refused "$tag, for an Apple release that is not in the history" fork check-tag "$tag"
    git tag -d "$tag" > /dev/null
done
git tag v1.7.1108
equals "a release" "1.7.1108 1.7.1-z8 1.7.1" "$(all)"
equals "its tag is accepted" 1.7.1108 "$(fork check-tag v1.7.1108)"
for tag in 1.7.1108 v1.7.108 v1.7.1100 v1.7.1200 v1.7.1 v1.7.1108-rc1 v1.7.01108 v1.7.1108.1; do
    git tag "$tag" 2> /dev/null || true
    refused "$tag is refused" fork check-tag "$tag"
done
equals "and those tags change nothing" "1.7.1108 1.7.1-z8 1.7.1" "$(all)"
commit later
refused "a release tag on an earlier commit" fork check-tag v1.7.1108
git tag v1.7.1199
equals "the last build of a base" "1.7.1199 1.7.1-z99 1.7.1" "$(all)"

git checkout -q -b apple 1.7.1
commit apple-next
git tag 1.8.0
git checkout -q main
git merge -q --no-ff -m "Merge 1.8.0" apple
equals "a newer Apple release without a fork release" "1.8.1000 1.8.0-z0+1" "$(fork version) $(fork release | sed 's/+.*/+1/')"
equals "its base" 1.8.0 "$(fork base)"
refused "the next build of the old base" bash -c "git tag v1.7.1201 && '$here/fork-version.sh' check-tag v1.7.1201"
git tag v1.8.1001
equals "the first build on x.y.0" "1.8.1001 1.8.0-z1 1.8.0" "$(all)"
equals "its tag is accepted" 1.8.1001 "$(fork check-tag v1.8.1001)"

# Programs that print a version line, as an install lays them out.
programs() {
    local name dir
    for name in bin/container bin/container-apiserver cluster cluster-hoststore container-core-clusters \
        container-core-images container-network-vmnet container-runtime-linux machine-apiserver; do
        case "$name" in
            bin/*) dir="$work/payload/$name" ;;
            *) dir="$work/payload/libexec/container/plugins/$name/bin/$name" ;;
        esac
        mkdir -p "$(dirname "$dir")"
        printf '#!/bin/sh\necho "%s version %s"\n' "${name#bin/}" "$1" > "$dir"
        chmod 755 "$dir"
    done
}
output() { "$here/check-version-output.sh" "$work/payload" "$1" "$2"; }
programs "1.7.1108 (build: release, commit: 1234567, fork: zannagh/container 1.7.1-z8)"
equals "programs of a release" 9 "$(output 1.7.1108 1.7.1-z8 | wc -l | tr -d ' ')"
refused "another release" output 1.7.1108 1.7.1-z9
programs "1.7.1-z7 (build: release, commit: 1234567)"
refused "a version that is not plain" output 1.7.1-z7 1.7.1-z7
programs "1.7.1108 (build: release, commit: 1234567)"
refused "a program without the fork field" output 1.7.1108 1.7.1-z8

# The line of socktainer's Package.swift that sets the container version it expects.
expect_version() { "$here/socktainer/expect-container-version.sh" "$work/Package.swift" "$1"; }
known='                .define("APPLE_CONTAINER_VERSION", to: "\"\(resolvedVersion(for: "container"))\""),'
printf 'before\n%s\nafter\n' "$known" > "$work/Package.swift"
expect_version 1.7.1108
equals "socktainer expects the fork's version" \
    'before|                .define("APPLE_CONTAINER_VERSION", to: "\"1.7.1108\""),|after|' "$(tr '\n' '|' < "$work/Package.swift")"
refused "an edited line is not edited again" expect_version 1.7.1108
printf '%s\n' "${known/APPLE_CONTAINER_VERSION/CONTAINER_VERSION_NOW}" > "$work/Package.swift"
refused "a renamed setting" expect_version 1.7.1108
printf '%s\n%s\n' "$known" "$known" > "$work/Package.swift"
refused "a setting that is there twice" expect_version 1.7.1108
printf '%s\n' "${known/resolvedVersion/pinnedVersion}" > "$work/Package.swift"
refused "a setting with another value" expect_version 1.7.1108

[ "$failed" = 0 ] && echo "all passed"
exit "$failed"
