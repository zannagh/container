#!/usr/bin/env bash
# The version of this fork, from the git tags.
#
#   fork-version.sh version          the plain version X.Y.N, for example 1.7.1108
#   fork-version.sh release          Apple's release and the fork's build, for example 1.7.1-z8,
#                                    or 1.7.1-z8+3 three commits after that release
#   fork-version.sh base             the Apple release this fork is based on, for example 1.7.1
#   fork-version.sh check-tag TAG    prints the version of a release tag; fails when TAG is not
#                                    one or is not the newest release in HEAD's history
#
# Clients compare versions as whole numbers separated by dots, so the version is plain X.Y.N.
# N = 1000 + 100 * (Apple's patch) + (build of this fork, 1 to 99):
#
#   Apple 1.7.1, build 8  ->  1.7.1108        Apple 1.8.0, build 1  ->  1.8.1001
#
# The 1000 keeps it apart from Apple's own versions: without it, the first build on 1.8.0
# would be 1.8.1. Release tags are v<version>. Older ones are v<Apple's version>-z<build> and
# are read the same way (v1.7.1-z7 is 1.7.1107). After a merge of a newer Apple release that has
# no fork release yet, the build is 0 (1.8.1000). Without any tag, or outside a git checkout,
# the version is 0.0.0.
set -euo pipefail

die() {
    echo "error: $*" >&2
    exit 1
}

# Prints "<X.Y> <Apple's patch> <build>" for a release tag; fails for anything else.
decode_tag() {
    local number patch build
    if [[ "$1" =~ ^v([0-9]+\.[0-9]+)\.([0-9]{1,2})-z([0-9]{1,2})$ ]]; then
        echo "${BASH_REMATCH[1]} $((10#${BASH_REMATCH[2]})) $((10#${BASH_REMATCH[3]}))"
    elif [[ "$1" =~ ^v([0-9]+\.[0-9]+)\.([1-9][0-9]{3,4})$ ]]; then
        number=$((BASH_REMATCH[2] - 1000))
        patch=$((number / 100))
        build=$((number % 100))
        [ "$build" -ge 1 ] || return 1
        echo "${BASH_REMATCH[1]} $patch $build"
    else
        return 1
    fi
}

# Prints the version for "<X.Y> <Apple's patch> <build>".
encode() { echo "$1.$((1000 + 100 * $2 + $3))"; }

# Exit 0 when x.y.z version $1 is newer than $2.
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }

# Prints "<version> <tag>" of the newest fork release in HEAD's history, if any.
newest_release() {
    local tag parts
    { git tag --merged HEAD --list 'v*' || true; } | while read -r tag; do
        parts="$(decode_tag "$tag")" || continue
        # shellcheck disable=SC2086 # three words
        echo "$(encode $parts) $tag"
    done | sort -V | tail -1
}

# Prints the newest Apple release in HEAD's history, if any (Apple's tags have no v).
newest_apple_tag() {
    { git tag --merged HEAD || true; } \
        | { grep -E '^[0-9]+\.[0-9]+\.[0-9]{1,2}$' || true; } | sort -V | tail -1
}

# Sets VERSION, BASE and RELEASE.
read_history() {
    local newest tag minor patch build apple ahead
    newest="$(newest_release)"
    apple="$(newest_apple_tag)"
    VERSION=0.0.0 BASE="$apple" RELEASE=unreleased
    if [ -n "$newest" ]; then
        VERSION="${newest%% *}"
        tag="${newest#* }"
        read -r minor patch build <<< "$(decode_tag "$tag")"
        BASE="$minor.$patch"
        ahead="$(git rev-list --count --first-parent "$tag..HEAD")"
        RELEASE="$BASE-z$build"
        [ "$ahead" = 0 ] || RELEASE="$RELEASE+$ahead"
    fi
    # The newest fork release is on an older Apple release (or there is none): build 0.
    if [ -n "$apple" ] && { [ -z "$newest" ] || newer "$apple" "$BASE"; }; then
        BASE="$apple"
        VERSION="$(encode "${apple%.*}" "${apple##*.}" 0)"
        RELEASE="$BASE-z0+$(git rev-list --count --first-parent "$apple..HEAD")"
    fi
}

check_tag() {
    local parts version
    parts="$(decode_tag "$1")" && [[ "$1" != *-z* ]] \
        || die "$1 is not a release tag: v<X.Y>.<1000 + 100 * Apple's patch + build>, build 1 to 99, for example v1.7.1108"
    # shellcheck disable=SC2086 # three words
    version="$(encode $parts)"
    read_history
    [ "$version" = "$VERSION" ] || die "$1 is not the version of this commit, which is $VERSION (on Apple's ${BASE:-unknown release})"
    [ "$BASE" = "$(newest_apple_tag)" ] \
        || die "$1 is for Apple's $BASE, but the newest Apple release in this commit's history is $(newest_apple_tag | grep . || echo unknown)"
    [[ "$RELEASE" != *+* ]] || die "$1 does not point at this commit"
    echo "$version"
}

case "${1:-}" in
    version) read_history; echo "$VERSION" ;;
    release) read_history; echo "$RELEASE" ;;
    base) read_history; echo "$BASE" ;;
    check-tag) check_tag "${2:?tag}" ;;
    *) die "usage: $0 version|release|base|check-tag TAG" ;;
esac
