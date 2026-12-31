# shellcheck shell=bash
# Keep status offline and leave the index untouched, even on a stat change.
checkout_changes() {
    GIT_NO_LAZY_FETCH=1 git --no-optional-locks -C "$1" status --porcelain --untracked-files=normal
}

# Print the commits of the default branch that this checkout lacks, newest first.
checkout_missing_commits() {
    git -C "$1" rev-parse --quiet --verify origin/HEAD >/dev/null || return 0
    git -C "$1" log --no-merges --format='%h %s' HEAD..origin/HEAD
}

checkout_hint() {
    echo "git status  ·  First commit or stash your repository changes."
}
