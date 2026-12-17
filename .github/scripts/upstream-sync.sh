#!/usr/bin/env bash
# Merge Apple's newest container release into the fork branch and open a pull request.
#
# Writes to $GITHUB_OUTPUT:
#   state   none      nothing new, or a sync branch for this release exists already
#           ready     merged without conflicts; CI decides whether it lands
#           conflict  the merge has conflicts; a draft pull request lists them
#           blocked   merged, but zannagh/containerization has no tag for the new
#                     containerization version yet; a draft pull request says so
#   branch, name, sha, pr
#
# Environment: TARGET (fork branch, default zannagh/main), UPSTREAM_URL, REQUESTED
# (optional upstream tag or branch instead of the newest release), GH_TOKEN for gh.
set -euo pipefail
shopt -s inherit_errexit 2> /dev/null || true

TARGET="${TARGET:-zannagh/main}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/apple/container.git}"
REQUESTED="${REQUESTED:-}"
OUT="${GITHUB_OUTPUT:-/dev/null}"
WORK="${RUNNER_TEMP:-$(mktemp -d)}"
HERE="$(cd "$(dirname "$0")" && pwd)"

emit() {
    echo "$1=$2" >> "$OUT"
    echo "$1=$2"
}

# Prints "<ref> <name>": the upstream ref to merge and a name for branch and title.
pick_upstream() {
    if [ -z "$REQUESTED" ]; then
        local latest
        latest="$(git tag --list | { grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' || true; } | sort -V | tail -1)"
        echo "$latest $latest"
    elif ! [[ "$REQUESTED" =~ ^[A-Za-z0-9._/-]+$ ]]; then
        echo "::error::Unexpected upstream ref: $REQUESTED" >&2
        return 1
    elif git rev-parse -q --verify "refs/tags/$REQUESTED" > /dev/null; then
        echo "$REQUESTED $REQUESTED"
    else
        echo "upstream/$REQUESTED ${REQUESTED//\//-}-$(git rev-parse --short=10 "upstream/$REQUESTED")"
    fi
}

# Merges $1 into the current branch. Package.resolved conflicts are taken from
# upstream (the pin script puts the fork back). Returns 1 on other conflicts and
# leaves their list in $WORK/conflicts.txt.
merge_upstream() {
    local ref="$1" name="$2" conflicts
    if git merge -q --no-ff --no-edit -m "Merge Apple container $name" "$ref" >&2; then
        return 0
    fi
    conflicts="$(git diff --name-only --diff-filter=U)"
    if [ "$conflicts" = "Package.resolved" ]; then
        git checkout -q --theirs Package.resolved
        git add Package.resolved
        git commit -q --no-edit
        return 0
    fi
    printf '%s\n' "$conflicts" > "$WORK/conflicts.txt"
    git merge --abort
    return 1
}

# A sync branch exists already. Open the pull request an earlier, failed run did
# not get to; otherwise there is nothing to do.
resume_branch() {
    local branch="$1" name="$2" ref="$3" prs
    prs="$(gh pr list --repo "$GITHUB_REPOSITORY" --head "$branch" --state all --json number --jq length)"
    if [ "$prs" != "0" ]; then
        echo "$branch exists already; finish or delete it to sync $name again"
        emit state none
        return 0
    fi
    echo "$branch exists without a pull request; opening one"
    emit state resumed
    "$TOOLS/upstream-sync-pr.sh" resumed "$branch" "$name" "$ref" "$WORK" >> "$OUT"
}

# Merges or, on conflicts, prepares the branch. Prints the state; leaves the
# commit to push in $WORK/head.
prepare_branch() {
    local ref="$1" name="$2" branch="$3" rc=0
    git checkout -q -B "$branch" "origin/$TARGET"
    if ! merge_upstream "$ref" "$name"; then
        # The branch carries upstream as it is; GitHub shows the conflicts against TARGET.
        git rev-parse "$ref^{commit}" > "$WORK/head"
        echo conflict
        return 0
    fi
    git rev-parse HEAD > "$WORK/head"
    "$TOOLS/pin-containerization.sh" > "$WORK/pin.txt" || rc=$?
    cat "$WORK/pin.txt" >&2
    git rev-parse HEAD > "$WORK/head"
    case "$rc" in
        0) echo ready ;;
        3) echo blocked ;;
        *) return "$rc" ;;
    esac
}

main() {
    # Run the helpers from a copy: the work tree changes under them.
    TOOLS="$WORK/sync-tools"
    mkdir -p "$TOOLS"
    cp "$HERE"/upstream-sync-pr.sh "$HERE"/pin-containerization.sh "$TOOLS/"

    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git remote add upstream "$UPSTREAM_URL" 2> /dev/null || git remote set-url upstream "$UPSTREAM_URL"
    git fetch --quiet --tags upstream
    git fetch --quiet origin "$TARGET"

    local upstream ref name branch state head
    upstream="$(pick_upstream)"
    read -r ref name <<< "$upstream"
    if [ -z "${ref:-}" ] || git merge-base --is-ancestor "$ref" "origin/$TARGET"; then
        echo "Nothing new upstream for $TARGET (${name:-no release found})"
        emit state none
        return 0
    fi
    branch="sync/$name"
    if git ls-remote --exit-code --heads origin "$branch" > /dev/null; then
        resume_branch "$branch" "$name" "$ref"
        return 0
    fi

    state="$(prepare_branch "$ref" "$name" "$branch")"
    head="$(cat "$WORK/head")"
    if ! git push -q origin "$head:refs/heads/$branch"; then
        echo "::error::Pushing $branch failed. The UPSTREAM_SYNC_TOKEN secret (Contents, Pull requests and Workflows) is needed when upstream changes .github/workflows." >&2
        return 1
    fi
    emit state "$state"
    "$TOOLS/upstream-sync-pr.sh" "$state" "$branch" "$name" "$ref" "$WORK" >> "$OUT"
}

main "$@"
