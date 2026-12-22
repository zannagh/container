#!/usr/bin/env bash
# Checks the version that the built programs print: check-version-output.sh <payload dir> <version> <release>
#
# <payload dir> holds bin/ and libexec/ as installed; <version> and <release> are what
# fork-version.sh prints. Every program must print "version <version>", where each dot-separated
# part is a whole number (clients that compare versions give up on anything else), and name
# this fork and its release in the separate fork field.
set -euo pipefail

payload="${1:?payload dir}"
version="${2:?version}"
release="${3:?release}"
plugins="$payload/libexec/container/plugins"

if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: $version is not a plain X.Y.Z version" >&2
    exit 1
fi

programs=("$payload/bin/container" "$payload/bin/container-apiserver")
for name in cluster cluster-hoststore container-core-clusters container-core-images \
    container-network-vmnet container-runtime-linux machine-apiserver; do
    programs+=("$plugins/$name/bin/$name")
done

failed=0
for program in "${programs[@]}"; do
    line="$("$program" --version)" || line="(--version failed)"
    printf '%s\n' "$line"
    reported="$(sed -nE 's/^.* version ([^ ]+) \(.*$/\1/p' <<< "$line")"
    if [ "$reported" != "$version" ]; then
        echo "error: $program reports version '$reported', expected $version" >&2
        failed=1
    fi
    if [[ "$line" != *", fork: zannagh/container $release)" ]]; then
        echo "error: $program does not name the fork release $release" >&2
        failed=1
    fi
done
exit "$failed"
