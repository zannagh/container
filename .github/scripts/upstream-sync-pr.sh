#!/usr/bin/env bash
# Open the pull request for an upstream sync branch and print "pr=<number>".
# Usage: upstream-sync-pr.sh <state> <branch> <name> <upstream ref> <work dir>
# Needs GH_TOKEN, GITHUB_REPOSITORY and TARGET.
set -euo pipefail

state="$1" branch="$2" name="$3" ref="$4" work="$5"
TARGET="${TARGET:-zannagh/main}"
body="$work/pr-body.md"

upstream_link() {
    if [[ "$ref" == upstream/* ]]; then
        echo "Upstream: https://github.com/apple/container/commits/${ref#upstream/}"
    else
        echo "Release notes: https://github.com/apple/container/releases/tag/$name"
    fi
}

write_ready() {
    cat <<EOF
Merges Apple's container $name into \`$TARGET\`. The merge applied without conflicts.

When CI on this pull request passes, the \`Upstream sync: land\` workflow fast-forwards \`$TARGET\` to this branch, so the pull request shows as merged. When CI fails, it marks this pull request as needing a human. To stop it from landing, convert it to a draft.

$(upstream_link)
EOF
    if [ -s "$work/pin.txt" ]; then
        printf '\nContainerization fork: %s\n' "$(cat "$work/pin.txt")"
    fi
}

write_conflict() {
    cat <<EOF
**Needs a human.** Merging Apple's container $name into \`$TARGET\` has conflicts in:

$(while read -r file; do printf -- '- %s%s%s\n' "\`" "$file" "\`"; done < "$work/conflicts.txt")

This branch holds upstream $name unchanged. To resolve, replace it with a merge on top of \`$TARGET\`, so that \`$TARGET\` stays the first parent:

\`\`\`sh
git fetch origin && git fetch --tags https://github.com/apple/container.git
git switch -C $branch origin/$TARGET
git merge $name            # resolve, then: git commit
.github/scripts/pin-containerization.sh
git push --force-with-lease origin $branch
\`\`\`

CI runs on the pushed branch. Merge with a merge commit (not squash), so the upstream tag stays in the history.

$(upstream_link)
EOF
}

write_blocked() {
    cat <<EOF
**Needs a human.** Apple's container $name merged into \`$TARGET\` without conflicts, but it moves containerization to a version that zannagh/containerization has no tag for yet:

$(cat "$work/pin.txt")

Tag the containerization fork for that version (\`v<version>-z0\`), then run \`.github/scripts/pin-containerization.sh\` on this branch and push. CI runs on the push.

$(upstream_link)
EOF
}

write_resumed() {
    cat <<EOF
**Needs a human.** An earlier sync run pushed \`$branch\` but stopped before it opened this pull request, so the branch was not checked. It holds either a merge of Apple's container $name on top of \`$TARGET\` or, if that merge had conflicts, upstream $name unchanged. Check the commits: if the merge is good, let CI finish and merge with a merge commit (not squash); otherwise rebuild the branch with a merge on top of \`$TARGET\` and push it.

$(upstream_link)
EOF
}

main() {
    local title draft=()
    case "$state" in
        ready) title="Merge Apple container $name"; write_ready > "$body" ;;
        conflict) title="[needs human] Merge Apple container $name"; write_conflict > "$body"; draft=(--draft) ;;
        resumed) title="[needs human] Merge Apple container $name"; write_resumed > "$body"; draft=(--draft) ;;
        blocked) title="[needs human] Merge Apple container $name"; write_blocked > "$body"; draft=(--draft) ;;
        *) echo "::error::Unknown state $state" >&2; return 1 ;;
    esac
    url="$(gh pr create --repo "$GITHUB_REPOSITORY" --base "$TARGET" --head "$branch" \
        --title "$title" --body-file "$body" ${draft[@]+"${draft[@]}"})"
    echo "Opened $url" >&2
    echo "pr=${url##*/}"
}

main "$@"
