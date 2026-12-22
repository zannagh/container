#!/usr/bin/env bash
# Make socktainer expect this fork's version: expect-container-version.sh <Package.swift> <version>
#
# socktainer compares the version of the container CLI and services with the Apple release in
# its Package.resolved. When they differ it warns, and it does not start the services by itself.
# This fork has versions of its own on top of the same Apple release (build-socktainer.sh
# checks that), so this puts the fork's version into the one line of Package.swift that sets it.
# Any other line than the known one stops the build: look at how socktainer sets it now.
set -euo pipefail

file="${1:?Package.swift}"
version="${2:?version}"
known='                .define("APPLE_CONTAINER_VERSION", to: "\"\(resolvedVersion(for: "container"))\""),'
wanted="                .define(\"APPLE_CONTAINER_VERSION\", to: \"\\\"$version\\\"\"),"

if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: $version is not a plain X.Y.Z version" >&2
    exit 1
fi
if [ "$(grep -cF APPLE_CONTAINER_VERSION "$file")" != 1 ] || ! grep -qxF -- "$known" "$file"; then
    echo "error: socktainer sets APPLE_CONTAINER_VERSION in another way than expected. Its Package.swift has:" >&2
    grep -nF APPLE_CONTAINER_VERSION "$file" >&2 || echo "  (nothing)" >&2
    echo "Expected exactly one line:" >&2
    printf '%s\n' "$known" >&2
    exit 1
fi
edited="$(mktemp)"
while IFS= read -r line || [ -n "$line" ]; do
    [ "$line" != "$known" ] || line="$wanted"
    printf '%s\n' "$line"
done < "$file" > "$edited"
cat "$edited" > "$file"
rm "$edited"
