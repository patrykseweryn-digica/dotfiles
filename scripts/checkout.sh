# shellcheck shell=bash
# Keep status offline and leave the index untouched, even on a stat change.
checkout_changes() {
    GIT_NO_LAZY_FETCH=1 git --no-optional-locks -C "$1" status --porcelain --untracked-files=normal
}

checkout_hint() {
    echo "git status  ·  First commit or stash your repository changes."
}
