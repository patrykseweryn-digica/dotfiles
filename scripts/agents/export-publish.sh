# shellcheck shell=bash
# Publish a confirmed export: branch, commit, push, pull request and merge.
# The auto-merge label lets GitHub merge once the repository checks pass.

EXPORT_POLL_SECONDS="${EXPORT_POLL_SECONDS:-5}"
EXPORT_WAIT_SECONDS="${EXPORT_WAIT_SECONDS:-420}"

export_git() {
    git -C "$EXPORT_GIT_DIR" "$@"
}

export_gh() (
    cd "$EXPORT_GIT_DIR" && gh "$@"
)

# Set EXPORT_BASE to the branch to publish to. Leave it empty, with the reason,
# if a pull request would fail or carry commits that are not part of the export.
prepare_export_publish() {
    local base branch reason=""
    EXPORT_BASE=""
    branch="$(export_git symbolic-ref --quiet --short HEAD)" || branch="(none)"
    if ! command -v gh >/dev/null; then
        reason="GitHub CLI (gh) is not installed"
    elif ! base="$(export_gh repo view --json defaultBranchRef --jq .defaultBranchRef.name 2>/dev/null)" ||
        [ -z "$base" ]; then
        reason="cannot reach GitHub; check: gh auth status"
    elif [ "$branch" != "$base" ]; then
        reason="current branch is $branch, not $base"
    elif ! export_git fetch --quiet origin "$base"; then
        reason="cannot fetch $base from origin"
    elif ! export_git merge-base --is-ancestor HEAD FETCH_HEAD; then
        reason="$base has commits that are not on GitHub"
    else
        EXPORT_BASE="$base"
        return 0
    fi
    echo "[WARN] Files will be saved without a commit or pull request: $reason" >&2
}

# Read by both exports: one "id<TAB>action<TAB>kind<TAB>name" row per change.
export_change_lines() {
    awk -F '\t' '{ printf "- %s %s: %s\n", tolower($2), $3, $4 }' "$1"
}

export_title() {
    awk -F '\t' '
        { n++; name = $4; if (!seen[$3]++) kinds = kinds (kinds ? ", " : "") $3 }
        END {
            title = "chore(export): save " (n == 1 ? $3 " " name : n " changes in " kinds)
            print (length(title) > 72 ? "chore(export): save " n " local change" (n == 1 ? "" : "s") : title)
        }
    ' "$1"
}

# Return to the default branch after GitHub merged the export branch.
finish_export_branch() {
    local base="$1" branch="$2"
    export_git fetch --quiet origin "$base" &&
        export_git switch --quiet "$base" &&
        export_git merge --quiet --ff-only FETCH_HEAD &&
        export_git branch --quiet -D "$branch" || {
        echo "[ERROR] The export is merged, but the checkout could not return to $base" >&2
        return 1
    }
}

# An interrupted wait leaves the checkout on its export branch.
resume_export_branch() {
    local branch state url base
    branch="$(export_git symbolic-ref --quiet --short HEAD)" || return 0
    case "$branch" in export/*) ;; *) return 0 ;; esac
    if ! IFS=$'\t' read -r state base url < <(export_gh pr view "$branch" \
        --json state,baseRefName,url --jq '[.state, .baseRefName, .url] | @tsv' 2>/dev/null); then
        echo "[ERROR] The previous export has no pull request. Run: $(export_retry_hint "$branch")" >&2
        return 1
    fi
    if [ "$state" != MERGED ]; then
        echo "[ERROR] The previous export is not merged yet: $url" >&2
        return 1
    fi
    finish_export_branch "$base" "$branch" || return 1
    echo "[INFO] Finished the previous export: $url"
}

export_retry_hint() {
    echo "git push -u origin $1 && gh pr create --fill --label auto-merge"
}

wait_for_export_merge() {
    local url="$1" deadline=$((SECONDS + EXPORT_WAIT_SECONDS)) state
    echo "[INFO] Waiting for checks and the merge. Ctrl+C is safe: GitHub still merges it."
    while [ "$SECONDS" -lt "$deadline" ]; do
        state="$(export_gh pr view "$url" --json state,mergeable,statusCheckRollup --jq '
            if .state != "OPEN" then .state
            elif .mergeable == "CONFLICTING" then "CONFLICT"
            elif any(.statusCheckRollup[]?;
                .conclusion | IN("FAILURE", "TIMED_OUT", "STARTUP_FAILURE")) then "FAILED"
            else "OPEN" end' 2>/dev/null)" || state=OPEN
        case "$state" in
        MERGED) return 0 ;;
        CONFLICT) echo "[ERROR] The export conflicts with newer changes: $url" >&2; return 1 ;;
        FAILED) echo "[ERROR] Checks failed, so the export is not merged: $url" >&2; return 1 ;;
        CLOSED) echo "[ERROR] The pull request was closed without a merge: $url" >&2; return 1 ;;
        esac
        sleep "$EXPORT_POLL_SECONDS"
    done
    echo "[WARN] Not merged yet. The next export checks it again: $url" >&2
    return 1
}

# The architecture map counts skills and names servers, so an export can make it
# stale, and the commit hook refuses a stale map. The checkout was clean before
# the export, so every difference in the map comes from this rebuild.
refresh_export_map() {
    local file
    [ -f "$EXPORT_GIT_DIR/scripts/build-architecture.py" ] || return 0
    (cd "$EXPORT_GIT_DIR" && python3 scripts/build-architecture.py) || return 1
    while IFS= read -r file; do
        EXPORT_TARGETS+=("$EXPORT_GIT_DIR/$file")
    done < <(export_git diff --name-only -- docs/architecture.json docs/architecture.svg)
}

# Restore the committed version of each file. Delete a file that has none.
restore_export_files() {
    local file
    export_git reset --quiet -- "$@" || return 1
    for file in "$@"; do
        if export_git ls-files --error-unmatch -- "$file" >/dev/null 2>&1; then
            export_git checkout --quiet -- "$file" || return 1
        else
            rm -f "$file" || return 1
        fi
    done
}

# Return to the clean checkout that the export started from. The live files on
# this machine stay as they are, so the next export offers the change again.
discard_failed_export() {
    local branch="$1" index file
    local -a files=("${EXPORT_TARGETS[@]}")
    for index in "${!EXPORT_CANDIDATES[@]}"; do
        cmp -s "${EXPORT_TARGETS[$index]}" "${EXPORT_CANDIDATES[$index]}" || {
            echo "[ERROR] The commit failed, and ${EXPORT_TARGETS[$index]} changed meanwhile." >&2
            echo "[ERROR] Nothing was removed. Review it on branch $branch." >&2
            return 1
        }
    done
    for file in docs/architecture.json docs/architecture.svg; do
        [ ! -e "$EXPORT_GIT_DIR/$file" ] || files+=("$EXPORT_GIT_DIR/$file")
    done
    if ! restore_export_files "${files[@]}" ||
        ! export_git switch --quiet "$EXPORT_BASE" ||
        ! export_git branch --quiet -D "$branch"; then
        echo "[ERROR] The commit failed, and so did the cleanup. Check: git status" >&2
        return 1
    fi
    echo "[ERROR] The commit failed, so the checkout is back as it was." >&2
    echo "[ERROR] Your changes are still on this machine. Fix the error above, then export again." >&2
}

publish_export() {
    local root="$1" branch title url
    branch="export/$(date +%Y%m%d-%H%M%S)"
    title="$(export_title "$root/selected")" || return 1
    log_info "Checking and committing. This can take a minute."
    # Ctrl+C stops the commit, not this script, so the cleanup below still runs.
    trap ':' INT
    if ! export_git switch --quiet -c "$branch" || ! refresh_export_map ||
        ! (cd "$EXPORT_GIT_DIR" &&
            "$DOTFILES_DIR/scripts/committer" "$title" "${EXPORT_TARGETS[@]}"); then
        trap '' INT
        discard_failed_export "$branch"
        trap - INT
        return 1
    fi
    trap - INT
    if ! export_git push --quiet -u origin "$branch" ||
        ! url="$(export_gh pr create --base "$EXPORT_BASE" --head "$branch" \
            --title "$title" --label auto-merge --body "$(
                echo 'Saves local changes chosen in `just export`:'
                echo
                export_change_lines "$root/selected"
            )")"; then
        echo "[ERROR] Committed on $branch, but not published. Run: $(export_retry_hint "$branch")" >&2
        return 1
    fi
    echo "[INFO] Opened $url"
    wait_for_export_merge "$url" || return 1
    finish_export_branch "$EXPORT_BASE" "$branch" || return 1
    echo "[INFO] Merged into $EXPORT_BASE: $url"
}
