# shellcheck shell=bash
# Skill lock normalization, check, pull, export, update, and offline plan commands.

APPLIED_SKILL_LOCK="${AGENT_SKILLS_DIR%/*}/.dotfiles-applied-skill-lock.json"

# Print runtime|directory for each skill directory: the shared store, then
# the Claude and Pi directories when their harness is active.
skill_runtime_rows() {
    printf 'Shared|%s\n' "$AGENT_SKILLS_DIR"
    ! runtime_active claude || printf 'Claude|%s\n' "$CLAUDE_SKILLS_DIR"
    ! runtime_active pi || printf 'Pi|%s\n' "$PI_SKILLS_DIR"
}

# Print label|candidate|target for each path that applying the staged
# skills in CANDIDATES replaces: the skill and docs directories of
# skill_runtime_rows, then the skill locks.
skill_apply_rows() {
    local candidates="$1"
    printf '%s|%s|%s\n' codex "${candidates}/codex" "$AGENT_SKILLS_DIR" \
        docs "${candidates}/docs" "$AGENT_DOCS_DIR"
    ! runtime_active claude ||
        printf '%s|%s|%s\n' claude "${candidates}/claude" "$CLAUDE_SKILLS_DIR" \
            docs-claude "${candidates}/docs-claude" "$CLAUDE_DOCS_DIR"
    ! runtime_active pi ||
        printf '%s|%s|%s\n' pi "${candidates}/pi" "$PI_SKILLS_DIR" \
            docs-pi "${candidates}/docs-pi" "$PI_DOCS_DIR"
    printf '%s|%s|%s\n' \
        skill-lock "${STAGED_SKILLS_ROOT}/live-lock.json" "$SKILL_LOCK_LIVE" \
        applied-lock "${STAGED_SKILLS_ROOT}/applied-lock.json" "$APPLIED_SKILL_LOCK"
}

normalize_skill_lock() {
    jq -e -S '
        select((.skills | type) == "object")
        | {
            # Remote skills track upstream, so drop the installer commit pin.
            skills: (.skills | map_values(
                del(.skillFolderHash, .installedAt, .updatedAt, .pluginName,
                    .commit)
            )),
            dismissed: (.dismissed // {})
        }
    ' "$1"
}

normalize_live_skill_lock() {
    local source_file="$1"
    local target_file="$2"
    local normalized installed_names
    normalized="$(mktemp)"
    installed_names="$(mktemp)"

    normalize_skill_lock "$source_file" >"$normalized" || {
        rm -f "$normalized" "$installed_names"
        return 1
    }
    write_live_skill_names "$AGENT_SKILLS_DIR" "$installed_names" || {
        rm -f "$normalized" "$installed_names"
        return 1
    }
    local status=0
    jq -e -S --rawfile installed "$installed_names" --argjson off "$(excluded_agent_json skills)" '
        ($installed | split("\n") | map(select(length > 0))) as $installed
        | .skills |= (
            delpaths($off | map([.])) | to_entries
            | map(
                .key as $key
                | (.value.skillPath // "" | split("/")) as $parts
                | if ($installed | index($key)) != null then
                    .
                  elif ($parts | length) >= 2 and
                       ($installed | index($parts[-2])) != null then
                    .key = $parts[-2]
                  else
                    empty
                  end
            )
            | group_by(.key)
            | if any(.[]; length > 1) then
                error("normalized skill names collide")
              else
                map(.[0]) | from_entries
              end
        )
    ' "$normalized" >"$target_file" || status=$?
    rm -f "$normalized" "$installed_names"
    return "$status"
}

# Only the installed Rex CLI stub is local. Never filter upstream staging.
is_rex_stub() {
    case "$1" in
    "$AGENT_SKILLS_DIR/rex" | "$CLAUDE_SKILLS_DIR/rex" | "$PI_SKILLS_DIR/rex") ;;
    *) return 1 ;;
    esac
    [ -f "$1/SKILL.md" ] || return 1
    awk '
        NR == 1 { if ($0 != "---") exit; next }
        /^---$/ { closed = 1; exit }
        /^name: rex$/ { rex = 1 }
        /^[^[:space:]]/ { metadata = ($0 == "metadata:") }
        metadata && /^  rex-stub: "[0-9]+"$/ { stub = 1 }
        END { exit !(rex && stub && closed) }
    ' "$1/SKILL.md"
}

# Every managed skill comes from an upstream lock entry. A live skill without
# one has no source to install it from on another machine.
build_live_skill_inventory() {
    local lock_target="$1"
    local unmanaged_target="$2"

    [ -f "$SKILL_LOCK_LIVE" ] || {
        echo "[ERROR] Missing live skill lock: $SKILL_LOCK_LIVE" >&2
        return 1
    }
    [ -d "$AGENT_SKILLS_DIR" ] || {
        echo "[ERROR] Missing live skill directory: $AGENT_SKILLS_DIR" >&2
        return 1
    }

    local live skill_path repo_lock="$SKILL_LOCK_REPO"
    if ! live="$(read_json_config "$SKILL_LOCK_LIVE")" ||
        ! normalize_live_skill_lock - "$lock_target" <<<"$live"; then
        echo "[ERROR] Invalid live skill lock: $SKILL_LOCK_LIVE" >&2
        return 1
    fi
    [ -f "$repo_lock" ] || repo_lock=/dev/null
    for skill_path in "$AGENT_SKILLS_DIR"/*; do
        is_rex_stub "$skill_path" && continue
        if { [ -d "$skill_path" ] && [ -f "${skill_path}/SKILL.md" ]; } ||
            { [ -f "$skill_path" ] && [[ "$skill_path" == *.skill ]]; }; then
            printf '%s\0' "${skill_path##*/}"
        fi
    done | jq -Rrs --argjson off "$(excluded_agent_json skills)" --slurpfile normalized "$lock_target" \
        --slurpfile live <(printf '%s\n' "$live") --slurpfile repo "$repo_lock" '
        split("\u0000")[] | select(length > 0) |
        select(. as $name | $off | index($name) | not) |
        select($normalized[0].skills[.] == null and
            $live[0].skills[.] == null and $repo[0].skills[.] == null)
    ' >"$unmanaged_target"
}

report_unmanaged_skills() {
    local unmanaged_file="$1"
    [ -s "$unmanaged_file" ] || return 0
    echo "[ERROR] Live skills without an upstream source:" >&2
    sed 's/^/  - /' "$unmanaged_file" >&2
    echo "Publish each skill upstream and install it with" \
        "'${SKILLS_CLI} add', or remove it." >&2
    return 1
}

write_expected_skill_names() {
    jq -r '.skills | keys[]' "$SKILL_LOCK_REPO" | sort -u >"$1"
}

# sync-claude.sh, replaced by the shared skill lock, linked skills to clones in
# this cache. Such a link is stale even when its target still exists.
# Without the cache the link dangles, so skip the readlink process.
is_legacy_skill_link() {
    local cache="${HOME}/.cache/claude-skill-repos"
    [ -d "$cache" ] && [ -L "$1" ] && [[ "$(readlink "$1")" == "$cache"/* ]]
}

write_live_skill_names() {
    local root="$1"
    local target_file="$2"
    local skill_path

    : >"$target_file" || return 1
    [ -d "$root" ] || return 1

    for skill_path in "$root"/*; do
        is_rex_stub "$skill_path" && continue
        is_legacy_skill_link "$skill_path" && continue
        if { [ -L "$skill_path" ] && [ -e "$skill_path" ]; } ||
            { [ -d "$skill_path" ] && [ -f "${skill_path}/SKILL.md" ]; } ||
            { [ -f "$skill_path" ] && [[ "$skill_path" == *.skill ]]; }; then
            printf '%s\n' "${skill_path##*/}"
        fi
    done | selected_skill_paths | sort -u >"$target_file"
}

selected_skill_paths() {
    if [ -z "$AGENT_EXCLUDED_FILE" ]; then
        cat
    else
        jq -Rr --argjson off "$(excluded_agent_json skills)" '
            select((split("/") | last) as $name | $off | index($name) | not)'
    fi
}

# Print dangling, looping and legacy links in a skill root. The test builtin needs
# no process per link; find errors stay on stderr and do not count as stale links.
list_stale_skill_links() {
    local link
    while IFS= read -r link; do
        if [ ! -e "$link" ] || is_legacy_skill_link "$link"; then
            printf '%s\n' "$link"
        fi
    done < <(find -H "$1" -mindepth 1 -maxdepth 1 -type l) | selected_skill_paths
}

cmd_lock_skills_export() {
    [ -f "$SKILL_LOCK_LIVE" ] || {
        log_info "No live skill-lock to export from"
        return 0
    }

    local tmp
    tmp=$(mktemp)
    if ! build_skill_export_candidate "$tmp" || ! validate_skill_export_tree "$tmp"; then
        rm -f "$tmp"
        echo "[ERROR] skills export failed" >&2
        return 1
    fi

    if [ -f "$SKILL_LOCK_REPO" ] && cmp -s "$tmp" "$SKILL_LOCK_REPO"; then
        rm -f "$tmp"
        log_info "Repo skill-lock already in sync"
    else
        mv "$tmp" "$SKILL_LOCK_REPO"
        log_info "Updated $SKILL_LOCK_REPO from live lock"
    fi
}

resolve_skill_source_ref() {
    local source_url="$1" ref="$2" result revision
    result="$(operation_run "skill source $source_url" "resolve $ref" \
        query --stdout -- git ls-remote "$source_url" "$ref")" || {
        echo "[ERROR] Could not resolve skill source: $source_url $ref" >&2
        return 1
    }
    revision="$(awk 'NR == 1 { print $1 }' <<<"$result")"
    if [ -z "$revision" ]; then
        echo "[ERROR] Skill source ref not found: $source_url $ref" >&2
        return 1
    fi
    printf '%s\t%s\t%s\n' "$source_url" "$ref" "$revision"
}

resolve_skill_source_refs() (
    jq -e '
        .skills | all(.[];
            .sourceType == "github" and
            (.sourceUrl | type == "string" and
                startswith("https://github.com/")) and
            ((.ref // "HEAD") | type == "string" and length > 0)
        )
    ' "$SKILL_LOCK_REPO" >/dev/null || {
        echo "[ERROR] Skill update requires resolvable GitHub sources" >&2
        return 1
    }

    local rows root source_url ref output lock_hash pid _slot failed
    local -a pids
    rows="$(jq -r '
        [.skills[] | {
            sourceUrl,
            ref: (.ref // "HEAD")
        }] | unique_by([.sourceUrl, .ref])[] |
        [.sourceUrl, .ref] | @tsv
    ' "$SKILL_LOCK_REPO")" || return 1
    root="$(mktemp -d)" || return 1
    trap 'rm -rf "$root"' EXIT
    set --
    while :; do
        pids=()
        for _slot in 1 2 3 4; do
            IFS=$'\t' read -r source_url ref || break
            [ -n "$source_url" ] || break
            output="$root/$#"
            resolve_skill_source_ref "$source_url" "$ref" \
                >"$output" 2>"${output}.err" &
            pids+=("$!")
            set -- "$@" "$output"
        done
        [ "${#pids[@]}" -gt 0 ] || break
        failed=false
        for pid in "${pids[@]}"; do
            wait "$pid" || failed=true
        done
        if [ "$failed" = true ]; then
            echo "[ERROR] Skill source ref resolution failed" >&2
            for ref_err in "$root"/*.err; do
                [ -f "$ref_err" ] || continue
                cat "$ref_err" >&2
            done
            return 1
        fi
    done <<<"$rows"

    lock_hash="$(git hash-object "$SKILL_LOCK_REPO")" || return 1
    jq -Rn --arg lock "$lock_hash" '
        {
            lock: $lock,
            sources: ([inputs | split("\t") |
                {key: (.[0] + "#" + .[1]), value: .[2]}] | from_entries)
        }
    ' "$@" </dev/null
)

cmd_skills_update() {
    [ "$#" -eq 0 ] || {
        echo "[ERROR] skills-update takes no arguments" >&2
        return 1
    }
    local current_refs cache_tmp
    current_refs="$(mktemp)" || return 1
    if ! resolve_skill_source_refs >"$current_refs"; then
        rm -f "$current_refs"
        return 1
    fi
    if [ -f "$SKILL_SOURCE_REFS" ] &&
        cmp -s "$current_refs" "$SKILL_SOURCE_REFS" &&
        cmd_skills_check >/dev/null 2>&1; then
        rm -f "$current_refs"
        # cmd_push_skills logs the skipped skills on the other path.
        log_skipped_agent_elements skill
        log_info "Global skills already match current upstream"
        return 0
    fi

    log_info "Updating global skills shared by Codex, Claude, and Pi..."
    if ! cmd_push_skills; then
        rm -f "$current_refs"
        return 1
    fi
    mkdir -p "$(dirname "$SKILL_SOURCE_REFS")" || {
        rm -f "$current_refs"
        return 1
    }
    cache_tmp="${SKILL_SOURCE_REFS}.tmp"
    cp "$current_refs" "$cache_tmp" && mv "$cache_tmp" "$SKILL_SOURCE_REFS"
    local status=$?
    rm -f "$current_refs" "$cache_tmp"
    return "$status"
}

verify_removed_upstream_skills() {
    local missing="$1" root missing_file groups group source_url ref checkout
    local inventory skill_file name install_name still_available=""
    root="$(mktemp -d)" || return 1
    missing_file="${root}/missing"
    printf '%s\n' "$missing" >"$missing_file"
    groups="$(jq -c --rawfile missing "$missing_file" '
        ($missing | split("\n") | map(select(length > 0))) as $missing |
        [.skills | to_entries[] | select(.key as $key |
            $missing | index($key)) | {
                name: .key,
                installName: (.value.installName // .key),
                sourceUrl: .value.sourceUrl,
                ref: (.value.ref // "HEAD")
            }] | group_by([.sourceUrl, .ref])[]
    ' "$SKILL_LOCK_REPO")" || { rm -rf "$root"; return 1; }
    local index=0
    while IFS= read -r group; do
        [ -n "$group" ] || continue
        source_url="$(jq -r '.[0].sourceUrl' <<<"$group")"
        ref="$(jq -r '.[0].ref' <<<"$group")"
        checkout="${root}/source-${index}"
        index=$((index + 1))
        if [ "$ref" = HEAD ]; then
            set -- git clone --quiet --depth 1 "$source_url" "$checkout"
        else
            set -- git clone --quiet --depth 1 --branch "$ref" \
                "$source_url" "$checkout"
        fi
        operation_run "skill source $source_url" "clone $ref" fetch -- "$@" || {
            rm -rf "$root"
            echo "[ERROR] Could not inspect upstream skills: $source_url $ref" >&2
            return 1
        }
        inventory="${checkout}.names"
        while IFS= read -r skill_file; do
            awk '
                NR == 1 && $0 == "---" { frontmatter = 1; next }
                frontmatter && $0 == "---" { exit }
                frontmatter && /^name:[[:space:]]*/ {
                    sub(/^name:[[:space:]]*/, "")
                    gsub(/^["'\'' ]+|["'\'' ]+$/, "")
                    print
                    exit
                }
            ' "$skill_file"
        done < <(find "$checkout" -type f -name SKILL.md -print) |
            sort -u >"$inventory"
        while IFS=$'\t' read -r name install_name; do
            if grep -qxF "$install_name" "$inventory"; then
                still_available="${still_available}${still_available:+$'\n'}${name}"
            else
                log_info "Accepting upstream-removed or renamed skill: $name"
            fi
        done < <(jq -r '.[] | [.name, .installName] | @tsv' <<<"$group")
    done <<<"$groups"
    rm -rf "$root"
    if [ -n "$still_available" ]; then
        echo "[ERROR] Removed or renamed managed skills still available upstream:" >&2
        printf '%s\n' "$still_available" | sed 's/^/  - /' >&2
        echo "For intentional removals, run: just export skills" >&2
        return 1
    fi
}

validate_skill_export_continuity() {
    local candidate_lock="$1"
    local repo_names candidate_names missing changed
    repo_names="$(mktemp)"
    candidate_names="$(mktemp)"
    jq -r '.skills | keys[]' "$SKILL_LOCK_REPO" | sort -u >"$repo_names"
    jq -r '.skills | keys[]' "$candidate_lock" | sort -u >"$candidate_names"
    missing="$(comm -23 "$repo_names" "$candidate_names")"
    rm -f "$repo_names" "$candidate_names"
    if [ -n "$missing" ] && ! verify_removed_upstream_skills "$missing"; then
        return 1
    fi

    changed="$(jq -r --slurpfile live "$candidate_lock" '
        .skills | to_entries[] |
        select($live[0].skills[.key] != null) |
        select(
            (.value | {source, sourceType, sourceUrl}) !=
            ($live[0].skills[.key] | {source, sourceType, sourceUrl})
        ) | .key
    ' "$SKILL_LOCK_REPO")"
    if [ -n "$changed" ]; then
        echo "[ERROR] Existing managed skill source changed:" >&2
        printf '%s\n' "$changed" | sed 's/^/  - /' >&2
        return 1
    fi
}

validate_skill_export_tree() {
    install_tree check --skill-lock "$1" || {
        echo "[ERROR] Export stopped. Update config/install-tree.toml and the skill lock together." >&2
        return 1
    }
}

preflight_skill_candidate() {
    local candidate_lock="$1" delta_lock delta_count status=0
    # Removing the last skill of an author can invalidate the tree even with an empty delta.
    validate_skill_export_tree "$candidate_lock" || return 1
    delta_lock="$(mktemp)" || return 1
    if [ -f "$SKILL_LOCK_REPO" ]; then
        jq -S --slurpfile base "$SKILL_LOCK_REPO" '
            ($base[0].skills // {}) as $old |
            {
                dismissed: (.dismissed // {}),
                skills: (
                    .skills | to_entries |
                    map(select($old[.key] != .value)) |
                    from_entries
                )
            }
        ' "$candidate_lock" >"$delta_lock" || {
            rm -f "$delta_lock"
            return 1
        }
    else
        cp "$candidate_lock" "$delta_lock" || {
            rm -f "$delta_lock"
            return 1
        }
    fi
    delta_count="$(jq '.skills | length' "$delta_lock")" || {
        rm -f "$delta_lock"
        return 1
    }
    if [ "$delta_count" -eq 0 ]; then
        rm -f "$delta_lock"
        log_info "No added or changed skills to preflight"
        return 0
    fi
    local SKILL_LOCK_REPO="$delta_lock"
    stage_locked_skills || status=$?
    cleanup_staged_skills
    rm -f "$delta_lock"
    return "$status"
}

report_non_portable_skills() {
    local non_portable_file="$1"
    [ -s "$non_portable_file" ] || return 0
    echo "[ERROR] Live skills with non-portable sources cannot be exported:" >&2
    sed 's/^/  - /' "$non_portable_file" >&2
    echo "Publish each skill to GitHub and reinstall it with" \
        "'${SKILLS_CLI} add', or remove it from ${AGENT_SKILLS_DIR}." >&2
    return 1
}

# Compare live skills with the last successful sync, not just today's repo.
# An unknown baseline cannot establish a local removal.
skill_export_changes() {
    local repo="$1" live="$2" applied
    applied="$(read_applied_skill_lock 2>/dev/null)" || applied='{"skills":{}}'
    jq -e --slurpfile repo "$repo" --slurpfile live "$live" '
        def source: {source, sourceType, sourceUrl};
        def origin: if . == null then null else source + {skillPath, ref, installName, runtimeName} end;
        .skills as $applied | $repo[0].skills as $wanted | $live[0].skills as $current |
        [($wanted + $current | keys[]) as $name |
            $wanted[$name] as $before | $current[$name] as $after |
            ($applied[$name] | origin) as $last |
            if ($after | origin) == $last then empty
            elif $before == null then {action: "ADD"}
            elif $after == null then
                if ($before | origin) == $last then {action: "REMOVE"} else empty end
            elif ($before | source) != ($after | source) then {action: "CHANGE SOURCE"}
            else empty end |
            . + {$name, $before, $after}]
    ' <<<"$applied"
}

build_skill_export_candidate() {
    local candidate_lock="$1" unmanaged non_portable changes tmp status=0
    unmanaged="$(mktemp)" || return 1
    build_live_skill_inventory "$candidate_lock" "$unmanaged" &&
        report_unmanaged_skills "$unmanaged" || status=$?
    rm -f "$unmanaged"
    [ "$status" -eq 0 ] || return 1

    # Apply only local changes to the repo inventory. Keep live dismissal settings.
    changes="$(skill_export_changes "$SKILL_LOCK_REPO" "$candidate_lock")" || return 1
    tmp="$(mktemp)" || return 1
    jq -S --slurpfile repo "$SKILL_LOCK_REPO" --slurpfile live "$candidate_lock" '
        . as $changes | $live[0] |
        .skills = reduce $changes[] as $change ($repo[0].skills;
            if $change.after == null then del(.[$change.name])
            else .[$change.name] = $change.after end)
    ' <<<"$changes" >"$tmp" && mv "$tmp" "$candidate_lock" || {
        rm -f "$tmp"
        return 1
    }

    non_portable="$(mktemp)" || return 1
    jq -r '
        def portable_github:
            .sourceType == "github" and
            (.source | type == "string" and
                test("^[a-zA-Z0-9_][a-zA-Z0-9_.-]*/[a-zA-Z0-9_][a-zA-Z0-9_.-]*$")) and
            (((.sourceUrl // "") | sub("\\.git$"; "")) ==
                ("https://github.com/" + .source)) and
            (.installName == null or
                (.installName | type == "string" and
                    test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$"))) and
            (.runtimeName == null or
                (.runtimeName | type == "string" and
                    test("^[a-zA-Z0-9][a-zA-Z0-9 ._-]*$"))) and
            all(.skillPath, .ref; . == null or
                (type == "string" and
                    test("^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$") and
                    (split("/") | all(. != ".." and . != "."))));
        .skills | to_entries[] |
        select((.value | portable_github) | not) |
        "\(.key) (\(.value.sourceType // "unknown"): \(.value.sourceUrl // .value.source // "unknown"))"
    ' "$candidate_lock" >"$non_portable" || {
        rm -f "$non_portable"
        return 1
    }
    report_non_portable_skills "$non_portable" || status=$?
    rm -f "$non_portable"
    [ "$status" -eq 0 ] || return 1

    validate_skill_export_continuity "$candidate_lock"
}

cmd_export_skills() (
    require_clean_export_checkout || return 1
    require_export_picker || return 1
    resume_export_branch || return 1

    local root name path reply EXPORT_BASE="" UNDO_COUNT=0 failed=false
    root="$(mktemp -d)" || return 1
    trap 'rm -rf "$root"' EXIT
    cp "$SKILL_LOCK_REPO" "$root/base" || return 1
    if [ ! -r "$AGENT_SKILLS_DIR" ] || [ ! -x "$AGENT_SKILLS_DIR" ]; then
        echo "[ERROR] Cannot read global skill directory: $AGENT_SKILLS_DIR" >&2
        return 1
    fi
    if ! jq -es 'length == 1 and (.[0].skills | type == "object" and
        all(to_entries[]; (.key | test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$")) and
            (.value | type == "object" and
                all(.source, .sourceType, .sourceUrl;
                    type == "string" and length > 0))))' "$SKILL_LOCK_LIVE" >/dev/null; then
        echo "[ERROR] Invalid live skill lock: $SKILL_LOCK_LIVE" >&2
        return 1
    fi
    build_live_skill_inventory "$root/live" "$root/unmanaged" || return 1
    if [ -s "$root/unmanaged" ]; then
        echo '[WARN] Not exportable: local skills without an upstream source' >&2
        sed 's/^/  - /' "$root/unmanaged" >&2
    fi

    # An installed directory without a usable entry is not a removal.
    local listed
    jq -rs '(.[0].skills + .[1].skills | keys[]) as $name |
        [$name, (.[2].skills | has($name))] | @tsv' \
        "$root/base" "$SKILL_LOCK_LIVE" "$root/live" >"$root/names" || return 1
    while IFS=$'\t' read -r name listed; do
        path="$AGENT_SKILLS_DIR/$name"
        if { [ -e "$path" ] || [ -L "$path" ]; } &&
            { [ ! -f "$path/SKILL.md" ] || [ ! -r "$path/SKILL.md" ] ||
                [ "$listed" != true ]; }; then
            printf '[ERROR] Incomplete local skill: %s\n' "$name" >&2
            return 1
        fi
    done <"$root/names"

    skill_export_changes "$root/base" "$root/live" >"$root/changes" || return 1
    jq '
        def source: if . == null then null
            else {source: (.sourceUrl // .source), skillPath, ref} end;
        map({id: .name, name, kind: "skills", path: ["skills", .name], keep: "",
            action: (if .action == "CHANGE SOURCE" then "CHANGE" else .action end),
            before: (.before | source), after: (.after | source)})
    ' "$root/changes" >"$root/rows.json" || return 1
    if jq -e 'length == 0' "$root/rows.json" >/dev/null; then
        log_info 'No global skill changes to export'
        return 0
    fi

    pick_export_changes "$root" || return 1
    [ -e "$root/selected" ] || return 0
    cut -f 1 "$root/undone" >"$root/undone-names" || return 1
    # Undo needs the whole lock entry, not the short form shown in the menu.
    jq --rawfile names "$root/undone-names" --slurpfile changes "$root/changes" '
        ($names | split("\n")) as $names |
        map(select(.id as $id | $names | index($id)) | .name as $name |
            .before = first($changes[0][] | select(.name == $name)).before)
    ' "$root/rows.json" >"$root/undo.json" || return 1
    # Read by export_question in scripts/agents/export.sh.
    # shellcheck disable=SC2034
    UNDO_COUNT="$(jq length "$root/undo.json")" || return 1

    cut -f 1 "$root/selected" >"$root/selected-names" || return 1
    jq -e -S --slurpfile changes "$root/changes" --rawfile selected "$root/selected-names" '
        def portable:
            with_entries(select(.key as $key | ["source", "sourceType",
                "sourceUrl", "skillPath", "ref", "installName", "runtimeName"] |
                index($key) != null)) |
            if .sourceType == "github" and
                (.source | type == "string" and test("^[a-zA-Z0-9_][a-zA-Z0-9_.-]*/[a-zA-Z0-9_][a-zA-Z0-9_.-]*$")) and
                ((.sourceUrl | sub("\\.git$"; "")) == ("https://github.com/" + .source)) and
                (.installName == null or
                    (.installName | type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9._-]*$"))) and
                (.runtimeName == null or
                    (.runtimeName | type == "string" and test("^[a-zA-Z0-9][a-zA-Z0-9 ._-]*$"))) and
                all(.skillPath, .ref; . == null or
                    (type == "string" and test("^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$") and
                        (split("/") | all(. != ".." and . != "."))))
            then . else error("selected skill has an invalid GitHub source or path") end;
        ($selected | split("\n") | map(select(length > 0))) as $names |
        reduce ($changes[0][] | select(.name as $name | $names | index($name))) as $change
            (. ; if $change.after == null then del(.skills[$change.name])
                 else .skills[$change.name] = ($change.after | portable) end)
    ' "$root/base" >"$root/candidate" || return 1

    if [ -s "$root/selected" ]; then
        echo '[PLAN] Selected skill changes:'
        diff -u "$root/base" "$root/candidate" || true
    fi
    print_undo_plan "$root/undo.json"
    [ ! -s "$root/selected" ] || prepare_export_publish
    printf '%s [y/N] ' "$(export_question "$(wc -l <"$root/selected" | tr -d ' ')")"
    read -r reply || reply=''
    case "$reply" in
    y | Y | yes | YES) ;;
    *) log_info 'Skill export cancelled; nothing changed'; return 0 ;;
    esac
    if [ ! -s "$root/selected" ]; then
        undo_export_changes "$root/undo.json"
        return
    fi
    log_info 'Checking the skills against their sources'
    preflight_skill_candidate "$root/candidate" || return 1
    require_clean_export_checkout || return 1
    cmp -s "$root/base" "$SKILL_LOCK_REPO" || {
        echo '[ERROR] Repository skill lock changed during export; retry' >&2
        return 1
    }
    # Read by apply_export_candidates in scripts/agents/export.sh.
    # shellcheck disable=SC2034
    EXPORT_TARGETS=("$SKILL_LOCK_REPO")
    # shellcheck disable=SC2034
    EXPORT_CANDIDATES=("$root/candidate")
    apply_export_candidates "$root" || return 1
    log_info 'Exported selected skill changes to the checkout'
    undo_export_changes "$root/undo.json" || failed=true
    [ -z "$EXPORT_BASE" ] || publish_export "$root" || failed=true
    [ "$failed" = false ]
)

cmd_pull_skills() {
    [ "$#" -eq 0 ] || {
        echo "[ERROR] pull-skills takes no arguments" >&2
        return 1
    }

    local candidate_dir candidate_lock reply
    candidate_dir="$(mktemp -d)"
    candidate_lock="${candidate_dir}/skill-lock.json"
    build_skill_export_candidate "$candidate_lock" || {
        rm -rf "$candidate_dir"
        return 1
    }

    if cmp -s "$SKILL_LOCK_REPO" "$candidate_lock"; then
        rm -rf "$candidate_dir"
        log_info "Shared skill inventory already matches live state"
        return 0
    fi
    diff -u "$SKILL_LOCK_REPO" "$candidate_lock" || true

    printf 'Apply this skill inventory? [y/N] '
    read -r reply || reply=""
    case "$reply" in
    y | Y | yes | YES)
        if ! preflight_skill_candidate "$candidate_lock" ||
            ! cp "$candidate_lock" "$SKILL_LOCK_REPO"; then
            rm -rf "$candidate_dir"
            return 1
        fi
        rm -rf "$candidate_dir"
        log_info "Updated shared skill inventory from live state"
        ;;
    *)
        rm -rf "$candidate_dir"
        echo "[ERROR] Skill pull cancelled; repository unchanged" >&2
        return 1
        ;;
    esac
}

prune_skill_dir() {
    local root="$1"
    local expected_file="$2"
    local skill_path skill_name

    mkdir -p "$root"
    for skill_path in "$root"/*; do
        [ -L "$skill_path" ] || [ -e "$skill_path" ] || continue
        is_rex_stub "$skill_path" && continue
        skill_name="$(basename "$skill_path")"

        if [ -L "$skill_path" ] && [ ! -e "$skill_path" ]; then
            rm "$skill_path"
            log_info "Removed stale skill link: $skill_path"
        elif { [ -L "$skill_path" ] ||
            { [ -d "$skill_path" ] && [ -f "${skill_path}/SKILL.md" ]; } ||
            { [ -f "$skill_path" ] && [[ "$skill_name" == *.skill ]]; }; } &&
            ! grep -qxF "$skill_name" "$expected_file"; then
            rm -rf "$skill_path"
            log_info "Removed skill outside inventory: $skill_path"
        fi
    done
}

cmd_skills_check() {
    local tmp_dir live_lock unmanaged repo_lock expected actual
    local root runtime missing extra stale failed=false
    tmp_dir="$(mktemp -d)"
    live_lock="${tmp_dir}/live-lock.json"
    unmanaged="${tmp_dir}/unmanaged.txt"
    repo_lock="${tmp_dir}/repo-lock.json"
    expected="${tmp_dir}/expected.txt"
    actual="${tmp_dir}/actual.txt"

    build_live_skill_inventory "$live_lock" "$unmanaged" || {
        rm -rf "$tmp_dir"
        return 1
    }
    normalize_skill_lock "$SKILL_LOCK_REPO" >"$repo_lock" || {
        rm -rf "$tmp_dir"
        echo "[ERROR] Invalid repository skill lock: $SKILL_LOCK_REPO" >&2
        return 1
    }

    if ! cmp -s "$repo_lock" "$live_lock"; then
        echo "[ERROR] Live skill lock differs from repository intent" >&2
        diff -u "$repo_lock" "$live_lock" >&2 || true
        failed=true
    fi
    report_unmanaged_skills "$unmanaged" || failed=true
    if runtime_active pi && ! pi_skills_link_current; then
        echo "[ERROR] Pi skill directory must link to $AGENT_SKILLS_DIR: $PI_SKILLS_DIR" >&2
        failed=true
    fi

    write_expected_skill_names "$expected"
    while IFS='|' read -r runtime root; do
        if ! write_live_skill_names "$root" "$actual"; then
            echo "[ERROR] Missing ${runtime} skill directory: $root" >&2
            failed=true
            continue
        fi

        missing="$(comm -23 "$expected" "$actual")"
        extra="$(comm -13 "$expected" "$actual")"
        stale="$(list_stale_skill_links "$root")"
        if [ -n "$missing" ]; then
            echo "[ERROR] ${runtime} missing skills:" >&2
            echo "$missing" | sed 's/^/  - /' >&2
            failed=true
        fi
        if [ -n "$extra" ]; then
            echo "[ERROR] ${runtime} unmanaged skills:" >&2
            echo "$extra" | sed 's/^/  - /' >&2
            failed=true
        fi
        if [ -n "$stale" ]; then
            echo "[ERROR] ${runtime} stale skill links:" >&2
            echo "$stale" | sed 's/^/  - /' >&2
            failed=true
        fi
    done < <(skill_runtime_rows)
    check_skill_docs || failed=true

    rm -rf "$tmp_dir"
    [ "$failed" = false ]
}

cmd_install_skills() {
    local plan status category action message failure=""
    # A fresh install has no live lock. The plan reports that as repairable.
    if ! plan="$(cmd_skills_plan 2>/dev/null)"; then
        echo "[ERROR] Could not check local skills. Run: ${DOTFILES_RUNNER:-just} status" >&2
        return 1
    fi

    # A repair can also have an EXPORT row. Read it before replacing anything.
    while IFS=$'\t' read -r status category action message; do
        case "$status:$category:$action" in
        PASS:skills:none)
            log_info "Runtime skills already match repository intent"
            return 0
            ;;
        UPDATE:skills:update) ;;
        FAIL:skills:update) failure="$message" ;;
        EXPORT:skills:export)
            [ -z "$failure" ] || echo "[ERROR] $failure" >&2
            echo "[BLOCKED] $message" >&2
            if [ ! -f "$SKILL_LOCK_LIVE" ] && [ ! -e "$APPLIED_SKILL_LOCK" ]; then
                # Export needs the lock, and only a finished install writes it.
                echo "Move these skills out of $CLAUDE_SKILLS_DIR and $AGENT_SKILLS_DIR, then run: ${DOTFILES_RUNNER:-just} install" >&2
                return 1
            fi
            echo "Run: ${DOTFILES_RUNNER:-just} export to save portable skills before reinstalling." >&2
            if [ -n "$failure" ]; then
                echo "If the skill lock is missing or invalid, restore $SKILL_LOCK_LIVE before exporting." >&2
            fi
            return 1
            ;;
        *) echo "[ERROR] Invalid skill plan" >&2; return 1 ;;
        esac
    done <<<"$plan"
    cmd_push_skills
}

# Harnesses that read one skills directory link it to ~/.agents/skills.
shared_skills_link_current() {
    [ -L "$1" ] && [ "$(readlink "$1")" = "$AGENT_SKILLS_DIR" ]
}

# Print names inside the real directory DIR that ~/.agents/skills lacks.
unmanaged_skills_in() {
    local dir="$1" entry name
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
    for entry in "$dir"/*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        name="$(basename "$entry")"
        if [ ! -e "${AGENT_SKILLS_DIR}/${name}" ] && [ ! -L "${AGENT_SKILLS_DIR}/${name}" ]; then
            printf '%s\n' "$name"
        fi
    done
}

# Replace DIR with a link to ~/.agents/skills unless that would hide a skill.
link_shared_skills_dir() {
    local dir="$1" unique
    ! shared_skills_link_current "$dir" || return 0
    unique="$(unmanaged_skills_in "$dir")"
    if [ -n "$unique" ]; then
        echo "[ERROR] Refusing to replace ${dir}: contains skills absent from ${AGENT_SKILLS_DIR}: $(format_plan_list "$unique")" >&2
        return 1
    fi
    mkdir -p "$AGENT_SKILLS_DIR" "$(dirname "$dir")" || return 1
    link_file "$AGENT_SKILLS_DIR" "$dir"
}

cmd_push_skills() {
    log_skipped_agent_elements skill
    stage_locked_skills || return 1
    if ! apply_staged_skills; then
        cleanup_staged_skills
        return 1
    fi
    cleanup_staged_skills
    ! runtime_active antigravity || sync_antigravity_skills || return 1
    sync_cursor_skills || return 1
    cmd_skills_check
}

read_applied_skill_lock() {
    if [ -e "$APPLIED_SKILL_LOCK" ] || [ -L "$APPLIED_SKILL_LOCK" ]; then
        normalize_skill_lock "$APPLIED_SKILL_LOCK"
        return
    fi

    # Older syncs recorded the Git blob hash only after skills applied.
    local hash lock
    hash="$(jq -er '.lock | select(test("^[0-9a-f]{40}([0-9a-f]{24})?$"))' \
        "$SKILL_SOURCE_REFS")" || return 1
    lock="$(GIT_NO_LAZY_FETCH=1 git -C "$DOTFILES_DIR" cat-file blob "$hash")" || return 1
    normalize_skill_lock /dev/stdin <<<"$lock"
}

is_retired_skill_entry() {
    local root="$1" name="$2" changes="$3"
    grep -Fxq -- $'retired\t'"$name" "$changes" || return 1
    if [ "$root" = "$AGENT_SKILLS_DIR" ] ||
        { [ "$root" = "$PI_SKILLS_DIR" ] && pi_skills_link_current; }; then
        [ ! -L "$root/$name" ]
    else
        [ -L "$root/$name" ] &&
            [ "$(readlink "$root/$name")" = "$AGENT_SKILLS_DIR/$name" ]
    fi
}

cmd_skills_plan() {
    local tmp_dir live_lock unmanaged repo_lock applied changes expected actual additions
    local runtime root name status=PASS
    local stale_links stale_names="" missing_names="" retired_names=""
    local docs_err docs_items missing_dirs=""
    local -a fail_reasons=() update_reasons=()
    local detail="" reason
    tmp_dir="$(mktemp -d)"
    live_lock="${tmp_dir}/live-lock.json"
    unmanaged="${tmp_dir}/unmanaged.txt"
    repo_lock="${tmp_dir}/repo-lock.json"
    applied="${tmp_dir}/applied.json"
    changes="${tmp_dir}/changes.tsv"
    expected="${tmp_dir}/expected.txt"
    actual="${tmp_dir}/actual.txt"

    if ! normalize_skill_lock "$SKILL_LOCK_REPO" >"$repo_lock"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    if ! build_live_skill_inventory "$live_lock" "$unmanaged"; then
        status=FAIL
        if [ -s "$unmanaged" ]; then
            fail_reasons+=("unmanaged: $(format_plan_list "$(cat "$unmanaged")")")
        else
            fail_reasons+=("live skill lock is missing or invalid")
        fi
        printf '{"skills":{}}\n' >"$live_lock"
    fi

    # An unknown baseline must never authorize removal of a local skill.
    # A repository skill that the selection excludes is never a local one.
    read_applied_skill_lock >"$applied" 2>/dev/null ||
        printf '{"skills":{}}\n' >"$applied"
    if ! jq -r --slurpfile repo "$repo_lock" --slurpfile old "$applied" '
        def origin: if . == null then null
            else {source, sourceType, sourceUrl, skillPath, ref} end;
        .skills | to_entries[] | .key as $name | (.value | origin) as $live |
        ($repo[0].skills[$name] | origin) as $wanted |
        select($wanted != $live) |
        if ($old[0].skills[$name] | origin) != $live then ["local", $name]
        elif $wanted == null then ["retired", $name]
        else empty end | @tsv
    ' "$live_lock" >"$changes"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    additions="$tmp_dir/additions.txt"
    if ! awk -F '\t' '$1 == "local" {print $2}' "$changes" >"$additions"; then
        rm -rf "$tmp_dir"
        return 1
    fi
    retired_names="$(awk -F '\t' '$1 == "retired" {print $2}' "$changes")"
    if [ -n "$retired_names" ]; then
        update_reasons+=("retired: $(format_plan_list "$retired_names")")
    fi
    if runtime_active pi && ! pi_skills_link_current; then
        status="$(merge_plan_status "$status" UPDATE)"
        update_reasons+=("Pi skills directory is not linked")
    elif [ "$status" = PASS ] && ! cmp -s "$repo_lock" "$live_lock"; then
        status=UPDATE
    fi

    write_expected_skill_names "$expected"
    while IFS='|' read -r runtime root; do
        if ! write_live_skill_names "$root" "$actual"; then
            status=FAIL
            missing_dirs="${missing_dirs:+${missing_dirs}$'\n'}${runtime}"
            continue
        fi
        local runtime_missing
        runtime_missing="$(comm -23 "$expected" "$actual")"
        if [ -n "$runtime_missing" ]; then
            status="$(merge_plan_status "$status" UPDATE)"
            missing_names="${missing_names:+${missing_names}$'\n'}${runtime_missing}"
        fi
        while IFS= read -r name; do
            if ! is_retired_skill_entry "$root" "$name" "$changes" &&
                ! printf '%s\n' "$name" >>"$additions"; then
                rm -rf "$tmp_dir"
                return 1
            fi
        done < <(comm -13 "$expected" "$actual")
        stale_links="$(list_stale_skill_links "$root")"
        if [ -n "$stale_links" ]; then
            status=FAIL
            while IFS= read -r name; do
                [ -n "$name" ] || continue
                stale_names="${stale_names:+${stale_names}$'\n'}${name##*/}"
            done <<<"$stale_links"
        fi
    done < <(skill_runtime_rows)
    [ -z "$missing_dirs" ] ||
        fail_reasons+=("missing skill dir: $(format_plan_list "$missing_dirs")")
    [ -z "$stale_names" ] ||
        fail_reasons+=("stale links: $(format_plan_list "$stale_names")")
    [ -z "$missing_names" ] ||
        update_reasons+=("missing: $(format_plan_list "$missing_names")")

    local docs_status=0
    docs_err="$(check_skill_docs 2>&1)" || docs_status=$?
    case "$docs_status" in
    0) ;;
    1)
        status="$(merge_plan_status "$status" UPDATE)"
        docs_items="$(sed -n 's/^\[ERROR\] [^ ]* missing support doc: //p' <<<"$docs_err")"
        if [ -n "$docs_items" ]; then
            update_reasons+=("missing docs: $(format_plan_list "$docs_items")")
        else
            update_reasons+=("missing support docs")
        fi
        ;;
    *)
        status=FAIL
        docs_items="$(sed -n 's/^\[ERROR\] Unsafe support doc path in //p' <<<"$docs_err")"
        if [ -n "$docs_items" ]; then
            fail_reasons+=("unsafe support doc: $(format_plan_list "$docs_items")")
        else
            fail_reasons+=("unsafe support doc path")
        fi
        ;;
    esac

    if [ -s "$additions" ]; then
        status="$(merge_plan_status "$status" EXPORT)"
    fi
    if [ "$status" = FAIL ]; then
        for reason in ${fail_reasons[@]+"${fail_reasons[@]}"}; do
            detail="${detail:+${detail}; }${reason}"
        done
    elif [ "$status" = UPDATE ]; then
        if [ "${#update_reasons[@]}" -eq 0 ]; then
            detail="skill lock out of sync"
        else
            for reason in "${update_reasons[@]}"; do
                detail="${detail:+${detail}; }${reason}"
            done
        fi
    fi
    emit_category_plan "$status" skills Skills "$(cat "$additions")" "$detail"
    # Sync repairs a FAIL by replacing the skills, so report local ones too.
    if [ "$status" = FAIL ] && [ -s "$additions" ]; then
        emit_category_plan EXPORT skills Skills "$(cat "$additions")"
    fi
    rm -rf "$tmp_dir"
}
