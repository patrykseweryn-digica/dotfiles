# shellcheck shell=bash
# Upstream skill staging, support docs, transactional apply, and rollback.

# The skills CLI owns these lock fields; the repository owns all others.
SKILL_LOCK_RUNTIME_FIELDS='def runtime_fields:
    {skillFolderHash, installedAt, updatedAt, pluginName}
    | with_entries(select(.value != null));'

STAGED_SKILLS_ROOT=""
STAGED_SKILLS_HOME=""
STAGED_SKILL_LOCK=""
SKILL_TX_TARGETS=()
SKILL_TX_BACKUPS=()
SKILL_TX_HAD_ORIGINAL=()

ensure_live_skill_lock() {
    mkdir -p "$(dirname "$SKILL_LOCK_LIVE")"

    if [ -L "$SKILL_LOCK_LIVE" ]; then
        local target
        target=$(readlink "$SKILL_LOCK_LIVE")
        if [ "$target" = "$SKILL_LOCK_REPO" ]; then
            local backup_dir="${HOME}/.dotfiles-backup"
            mkdir -p "$backup_dir"
            local backup
            backup="${backup_dir}/.skill-lock.json.legacy.$(date +%Y%m%d%H%M%S)"
            cp -L "$SKILL_LOCK_LIVE" "$backup"
            rm "$SKILL_LOCK_LIVE"
            log_info "Removed legacy symlink, backup at $backup"
        fi
    fi

    [ -f "$SKILL_LOCK_REPO" ] || {
        echo "[ERROR] Repo skill-lock missing: $SKILL_LOCK_REPO" >&2
        return 1
    }

    local tmp
    tmp=$(mktemp)
    if [ -f "$SKILL_LOCK_LIVE" ]; then
        jq -s "$SKILL_LOCK_RUNTIME_FIELDS"'
          .[0] as $live | .[1] as $repo |
          {
            dismissed: $repo.dismissed,
            skills: ($repo.skills | with_entries(
              .key as $k |
              .value = (($live.skills[$k] // {} | runtime_fields) * .value)
            ))
          } + ($live | del(.skills, .dismissed))
        ' "$SKILL_LOCK_LIVE" "$SKILL_LOCK_REPO" >"$tmp" || {
            rm -f "$tmp"
            echo "[ERROR] Failed to merge live lock" >&2
            return 1
        }
    else
        cp "$SKILL_LOCK_REPO" "$tmp"
    fi

    if [ -f "$SKILL_LOCK_LIVE" ] && cmp -s "$tmp" "$SKILL_LOCK_LIVE"; then
        rm -f "$tmp"
    else
        mv "$tmp" "$SKILL_LOCK_LIVE"
        log_info "Wrote $SKILL_LOCK_LIVE from repo intent"
    fi
}

cleanup_staged_skills() {
    if [ -n "$STAGED_SKILLS_ROOT" ] && [ -d "$STAGED_SKILLS_ROOT" ]; then
        rm -rf "$STAGED_SKILLS_ROOT"
    fi
    STAGED_SKILLS_ROOT=""
    STAGED_SKILLS_HOME=""
    STAGED_SKILL_LOCK=""
}

set_staged_skill_runtime_name() {
    local skill_file="$1"
    local runtime_name="$2"
    local tmp="${skill_file}.tmp"

    if ! awk -v runtime_name="$runtime_name" '
        NR == 1 {
            if ($0 != "---") exit 1
            in_frontmatter = 1
        }
        in_frontmatter && NR > 1 && $0 == "---" {
            if (name_count != 1) exit 1
            in_frontmatter = 0
        }
        in_frontmatter && /^name:[[:space:]]*/ {
            name_count++
            print "name: " runtime_name
            next
        }
        { print }
        END {
            if (in_frontmatter || name_count != 1) exit 1
        }
    ' "$skill_file" >"$tmp"; then
        rm -f "$tmp"
        echo "[ERROR] Invalid skill frontmatter: $skill_file" >&2
        return 1
    fi
    mv "$tmp" "$skill_file"
}

merge_staged_skill_lock() {
    local staged_lock="$1"
    local target_lock="$2"

    jq -e -S --slurpfile staged "$staged_lock" "$SKILL_LOCK_RUNTIME_FIELDS"'
        ($staged[0].skills // {}) as $live
        | {
            dismissed: (.dismissed // {}),
            skills: (
                .skills
                | to_entries
                | map(
                    .key as $key
                    | .value as $repo
                    | ($repo.installName // $key) as $install_name
                    | (($repo.skillPath // "") | split("/") | .[-2]) as $path_name
                    | .value = (
                        ($live[$key] //
                         $live[$install_name] //
                         $live[$path_name] //
                         {} | runtime_fields) * $repo
                    )
                )
                | from_entries
            )
        }
    ' "$SKILL_LOCK_REPO" >"$target_lock"
}

# Upstream can hold two copies of one skill. The skills CLI records the
# path it resolved; fail when that path differs from the inventory.
check_staged_skill_paths() {
    local staged_lock="$1" mismatches

    mismatches=$(jq -r --slurpfile staged "$staged_lock" '
        ($staged[0].skills // {}) as $live
        | .skills | to_entries[]
        | .key as $key
        | .value as $repo
        | ($repo.installName // $key) as $install_name
        | (($repo.skillPath // "") | split("/") | .[-2]) as $path_name
        | ($live[$key] // $live[$install_name] // $live[$path_name] // {})
        | (.skillPath // "") as $resolved
        | select($resolved != "" and $resolved != ($repo.skillPath // ""))
        | "[ERROR] Skill \($key) resolved from \($resolved); " +
          "inventory expects \($repo.skillPath // "no path")"
    ' "$SKILL_LOCK_REPO") || {
        echo "[ERROR] Cannot compare staged skill paths: $staged_lock" >&2
        return 1
    }
    [ -z "$mismatches" ] && return 0
    printf '%s\n' "$mismatches" >&2
    return 1
}

# Print "<skill>\t<path>" for each ../../docs/<path> link in locked skills.
# Fail on a path that leaves the docs directory.
skill_doc_rows() (
    set -o pipefail
    local skills_root="$1" names="${2:-}" name skill_file
    if [ -z "$names" ]; then
        names="$(jq -r '.skills | keys[]' "$SKILL_LOCK_REPO")" || return 1
    fi
    case "$skills_root" in /*) ;; *) skills_root="./$skills_root" ;; esac
    set --
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        skill_file="${skills_root}/${name}/SKILL.md"
        [ -f "$skill_file" ] && set -- "$@" "$skill_file"
    done <<<"$names"
    [ "$#" -gt 0 ] || return 0
    awk '
        BEGIN { prefix = length("](../../docs/") }
        FNR == 1 {
            count = split(FILENAME, parts, "/")
            name = parts[count - 1]
        }
        {
            line = $0
            while (match(line, /\]\(\.\.\/\.\.\/docs\/[^)#[:space:]]+/)) {
                path = substr(line, RSTART + prefix, RLENGTH - prefix)
                line = substr(line, RSTART + RLENGTH)
                if (path ~ /^\// || ("/" path "/") ~ /\/(\.|\.\.)\//) {
                    print "[ERROR] Unsafe support doc path in " name ": docs/" path > "/dev/stderr"
                    failed = 1
                } else {
                    print name "\t" path
                }
            }
        }
        END { if (failed) exit 1 }
    ' "$@" | LC_ALL=C sort -u
)

# Resolve a support doc in the skill's upstream package, next to skills/.
skill_doc_url() {
    local name="$1" path="$2"

    jq -er --arg name "$name" --arg path "$path" '
        .skills[$name] as $skill |
        ($skill.sourceUrl // "") as $url |
        ($skill.skillPath // "" | split("/")) as $parts |
        select($url | test("^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) |
        select(($parts | length) >= 3) |
        ($url | sub("^https://github\\.com/"; "") | sub("\\.git$"; "")) as $repo |
        ($parts[0:-3] + ["docs"] + ($path | split("/")) |
            map(@uri) | join("/")) as $file |
        ($skill.ref // "HEAD" | @uri) as $ref |
        "https://api.github.com/repos/\($repo)/contents/\($file)?ref=\($ref)"
    ' "$SKILL_LOCK_REPO" 2>/dev/null || {
        echo "[ERROR] Cannot resolve support doc docs/${path} for ${name}: the source is not a GitHub skill path" >&2
        return 1
    }
}

# Download every support doc that a staged skill links.
# Validate the complete upstream inventory first. During sync reuse existing
# skill bodies for unchanged sources, then repair links and missing docs.
reuse_installed_skills() {
    local staged="${STAGED_SKILLS_HOME:?}/.agents/skills" name names
    local kept="$STAGED_SKILLS_ROOT/reused"
    [ -f "$SKILL_LOCK_LIVE" ] || return 0
    names="$(jq -r --slurpfile live "$SKILL_LOCK_LIVE" '
        def origin: {source, sourceType, sourceUrl, skillPath, ref, installName, runtimeName};
        .skills | to_entries[] | .key as $name |
        select((.value | origin) == ($live[0].skills[$name] | origin)) | $name
    ' "$SKILL_LOCK_REPO")" || return 1
    : >"$kept"
    while IFS= read -r name; do
        case "$name" in "" | . | .. | */*) continue ;; esac
        [ -f "$AGENT_SKILLS_DIR/$name/SKILL.md" ] || continue
        [ ! -L "$AGENT_SKILLS_DIR/$name" ] || continue
        rm -rf "${staged:?}/${name:?}" || return 1
        cp -a "$AGENT_SKILLS_DIR/$name" "$staged/" || return 1
        printf '%s\n' "$name" >>"$kept"
    done <<<"$names"
    jq -e --rawfile names "$kept" --slurpfile live "$SKILL_LOCK_LIVE" '
        reduce ($names | split("\n")[] | select(length > 0)) as $name
            (.; .skills[$name] = $live[0].skills[$name])
    ' "$STAGED_SKILL_LOCK" >"$kept.json" && mv "$kept.json" "$STAGED_SKILL_LOCK"
}

stage_skill_docs() {
    local docs_root="${STAGED_SKILLS_ROOT}/docs"
    local rows="${STAGED_SKILLS_ROOT}/doc-rows"
    local sources="${STAGED_SKILLS_ROOT}/doc-sources"
    local name path url existing target status
    # The raw host can throttle while the contents API still serves the file.
    # GitHub asks clients to wait a minute or more after a secondary rate
    # limit, so the retry window must outlast its Retry-After delay.
    # curl 8.7 (macOS) reports HTTP/2 errors as exit 56 and then skips
    # --retry for HTTP 429; HTTP/1.1 keeps 429 retryable.
    local -a curl_args=(-fsS --http1.1 --retry 3 --retry-max-time 180
        --connect-timeout 10 --max-time 30
        -H 'Accept: application/vnd.github.raw+json')
    # URLs are built for api.github.com only; never follow token-bearing redirects.
    [ -z "${GITHUB_TOKEN:-}" ] ||
        curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")

    mkdir -p "$docs_root" || return 1
    : >"$sources"
    skill_doc_rows "${STAGED_SKILLS_HOME}/.agents/skills" >"$rows" || return 1
    while IFS=$'\t' read -r name path; do
        if [ "${DOTFILES_UPDATE_MODE:-}" = sync ] && [ -f "$AGENT_DOCS_DIR/$path" ]; then
            mkdir -p "$(dirname "$docs_root/$path")" || return 1
            cp "$AGENT_DOCS_DIR/$path" "$docs_root/$path" || return 1
            continue
        fi
        url="$(skill_doc_url "$name" "$path")" || return 1
        existing="$(awk -F '\t' -v path="$path" \
            '$1 == path { print $2; exit }' "$sources")"
        [ "$existing" != "$url" ] || continue
        # Packages may ship the same doc; a second source must match it.
        target="${docs_root}/${path}"
        [ -z "$existing" ] || target="${STAGED_SKILLS_ROOT}/doc-candidate"
        mkdir -p "$(dirname "${docs_root}/${path}")" || return 1
        status="$(operation_run "support doc docs/${path}" "download for ${name}" fetch --stdout -- \
            curl "${curl_args[@]}" -w '%{http_code}' -o "$target" "$url")" || {
            echo "[ERROR] Failed to download support doc docs/${path} for ${name}" >&2
            return 1
        }
        if [ "$status" != 200 ]; then
            echo "[ERROR] Support doc docs/${path} for ${name}: expected HTTP 200, got ${status}" >&2
            return 1
        fi
        if [ -n "$existing" ] && ! cmp -s "$target" "${docs_root}/${path}"; then
            echo "[ERROR] Support doc docs/${path} differs between ${existing} and ${url}" >&2
            return 1
        fi
        printf '%s\t%s\n' "$path" "$url" >>"$sources"
    done <"$rows"
}

# Report support docs that a runtime cannot reach from its skill links.
# A runtime resolves ../../docs lexically from its own skill directory.
# Return 1 for a missing doc and 2 for an unsafe link.
check_skill_docs() {
    local runtime root rows name path failed=false unsafe=false
    local names canonical_root agent_rows="" agent_scanned=false agent_unsafe=false
    local reuse_agent link_target

    names="$(jq -r '.skills | keys[]' "$SKILL_LOCK_REPO")" || return 2
    while IFS='|' read -r runtime root; do
        canonical_root="$root"
        if [ -L "$root" ]; then
            link_target="$(readlink "$root")"
            case "$link_target" in
            /*) canonical_root="$link_target" ;;
            *) canonical_root="$(dirname "$root")/$link_target" ;;
            esac
        fi
        reuse_agent=false
        if [ "$agent_scanned" = true ]; then
            if [ "$canonical_root" = "$AGENT_SKILLS_DIR" ]; then
                reuse_agent=true
            elif [ -d "$root" ]; then
                reuse_agent=true
                while IFS= read -r name; do
                    [ -n "$name" ] || continue
                    if [ -e "${root}/${name}/SKILL.md" ]; then
                        if [ ! -L "${root}/${name}" ] ||
                            [ "$(readlink "${root}/${name}")" != "${AGENT_SKILLS_DIR}/${name}" ]; then
                            reuse_agent=false
                            break
                        fi
                    elif [ -e "${AGENT_SKILLS_DIR}/${name}/SKILL.md" ]; then
                        reuse_agent=false
                        break
                    fi
                done <<<"$names"
            fi
        fi
        if [ "$reuse_agent" = true ]; then
            rows="$agent_rows"
            [ "$agent_unsafe" = false ] || unsafe=true
        else
            if rows="$(skill_doc_rows "$root" "$names")"; then
                if [ "$canonical_root" = "$AGENT_SKILLS_DIR" ]; then
                    agent_rows="$rows"
                    agent_scanned=true
                fi
            else
                unsafe=true
                if [ "$canonical_root" = "$AGENT_SKILLS_DIR" ]; then
                    agent_rows="$rows"
                    agent_scanned=true
                    agent_unsafe=true
                fi
            fi
        fi
        while IFS=$'\t' read -r name path; do
            [ -n "$path" ] || continue
            [ -f "${root%/*}/docs/${path}" ] && continue
            echo "[ERROR] ${runtime} missing support doc: ${name} -> docs/${path}" >&2
            failed=true
        done <<<"$rows"
    done < <(skill_runtime_rows)
    [ "$unsafe" = false ] || return 2
    [ "$failed" = false ]
}

# The skills CLI and support doc downloads call the GitHub API. Without a
# token they share the anonymous limit of 60 requests per hour, which one
# skill sync exhausts. Reuse the GitHub CLI login when no token is set.
ensure_github_token() {
    [ -z "${GITHUB_TOKEN:-}" ] || return 0
    if [ -n "${GH_TOKEN:-}" ]; then
        export GITHUB_TOKEN="$GH_TOKEN"
        return 0
    fi
    command -v gh >/dev/null 2>&1 || return 0
    local token
    token="$(gh auth token --hostname github.com 2>/dev/null)" || return 0
    [ -z "$token" ] || export GITHUB_TOKEN="$token"
}

# Build a PATH without mise shims and with the real Node bin dir first, so
# child processes running under a disposable HOME never trigger mise shims.
stage_skill_path() {
    local shims_dir="${HOME}/.local/share/mise/shims"
    local node_bin="" node_dir="" entry clean_path="" old_ifs="$IFS"

    node_bin="$(command -v node 2>/dev/null || true)"
    case "$node_bin" in
    "" | "${shims_dir}/"*)
        if command -v mise >/dev/null 2>&1; then
            node_bin="$(mise which node 2>/dev/null || true)"
        elif [ -x "${HOME}/.local/bin/mise" ]; then
            node_bin="$("${HOME}/.local/bin/mise" which node 2>/dev/null || true)"
        fi
        ;;
    esac
    if [ -n "$node_bin" ] && [ -x "$node_bin" ]; then
        node_dir="$(dirname "$node_bin")"
    fi

    IFS=':'
    for entry in $PATH; do
        [ -n "$entry" ] || continue
        [ "$entry" != "$shims_dir" ] || continue
        clean_path="${clean_path:+${clean_path}:}${entry}"
    done
    IFS="$old_ifs"

    if [ -n "$node_dir" ]; then
        printf '%s:%s\n' "$node_dir" "$clean_path"
    else
        printf '%s\n' "$clean_path"
    fi
}

# Install one source group into its own HOME and skills CLI lock, so groups
# can run in parallel without sharing state.
stage_skill_group() {
    local group_dir="$1" skills_cli="$2" stage_path="$3"
    local meta tag f1 f2 f3 source="" install_source="" names=""
    local group_skills missing unreadable="" name runtime_name skill_file
    local problems actual_skills=""
    local -a command_args=(add -g)
    local -a expected_names=() item_pairs=()

    meta="$(jq -r '
        "META\t" + .[0].source + "\t" + .[0].installSource + "\t" + (map(.name) | join(", ")),
        (.[] | "ITEM\t" + .name + "\t" + .installName + "\t" + .runtimeName)
    ' "${group_dir}/group.json")" || return 1
    while IFS=$'\t' read -r tag f1 f2 f3; do
        case "$tag" in
        META)
            source="$f1"
            install_source="$f2"
            names="$f3"
            command_args+=("$install_source" --skill)
            ;;
        ITEM)
            command_args+=("$f2")
            expected_names+=("$f1")
            item_pairs+=("${f1}"$'\t'"${f3}")
            ;;
        esac
    done <<<"$meta"
    [ "${DOTFILES_VERBOSE:-0}" != 1 ] ||
        log_info "Staging current skills: $names (from $install_source)"
    command_args+=(--agent codex -y --full-depth)
    # Staging uses a disposable HOME; a stopped clone leaves runtimes intact.
    # The CLI moves its lock to XDG_STATE_HOME when set; keep it in HOME.
    operation_run "skills from $source" "stage $names" fetch -- \
        env -u XDG_STATE_HOME HOME="${group_dir}/home" \
        PATH="$stage_path" \
        SKILL_LOCK_LIVE="${group_dir}/home/.agents/.skill-lock.json" \
        "$skills_cli" "${command_args[@]}" || {
        echo "[ERROR] Failed to stage current skills: $names (from $source)" >&2
        return 1
    }

    group_skills="${group_dir}/home/.agents/skills"
    mkdir -p "$group_skills" || return 1
    if [ "${#expected_names[@]}" -gt 0 ]; then
        printf '%s\n' "${expected_names[@]}" |
            sort -u >"${group_dir}/expected-skills" || return 1
    else
        : >"${group_dir}/expected-skills"
    fi
    write_live_skill_names "$group_skills" "${group_dir}/actual-skills" ||
        return 1
    actual_skills=$'\n'"$(<"${group_dir}/actual-skills")"$'\n'

    missing="$(comm -23 "${group_dir}/expected-skills" \
        "${group_dir}/actual-skills")"
    local pair
    for pair in ${item_pairs[@]+"${item_pairs[@]}"}; do
        name="${pair%%$'\t'*}"
        runtime_name="${pair#*$'\t'}"
        [ -n "$name" ] || continue
        case "$actual_skills" in
        *$'\n'"${name}"$'\n'*) ;;
        *) continue ;;
        esac
        skill_file="${group_skills}/${name}/SKILL.md"
        if [ ! -r "$skill_file" ]; then
            unreadable="${unreadable}${unreadable:+$'\n'}${name}"
            continue
        fi
        if [ -n "$runtime_name" ]; then
            set_staged_skill_runtime_name "$skill_file" "$runtime_name" ||
                return 1
        fi
    done

    if [ -n "$missing" ] || [ -n "$unreadable" ]; then
        problems="$(printf '%s\n%s\n' "$missing" "$unreadable" |
            awk 'NF && !seen[$0]++')"
        echo "[ERROR] Staged skills missing from ${install_source}:" >&2
        printf '%s\n' "$problems" | sed 's/^/  - /' >&2
        echo "  cause: skills CLI exited 0 without installing them" \
            "(removed or renamed upstream, or installName mismatch)" >&2
        echo "  next: verify upstream or remove stale local skills, then retry" >&2
        echo "  log: $(operation_log_path)" >&2
        return 1
    fi
    if ! cmp -s "${group_dir}/expected-skills" \
        "${group_dir}/actual-skills"; then
        echo "[ERROR] Staged skill inventory differs from repository lock (${install_source})" >&2
        diff -u "${group_dir}/expected-skills" \
            "${group_dir}/actual-skills" >&2 || true
        return 1
    fi
}

stage_locked_skills() {
    cleanup_staged_skills
    ensure_github_token
    [ -f "$SKILL_LOCK_REPO" ] || {
        echo "[ERROR] Repo skill-lock missing: $SKILL_LOCK_REPO" >&2
        return 1
    }

    STAGED_SKILLS_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-skills.XXXXXX")" || {
        echo "[ERROR] Failed to create skill staging directory" >&2
        return 1
    }
    STAGED_SKILLS_HOME="${STAGED_SKILLS_ROOT}/home"
    STAGED_SKILL_LOCK="${STAGED_SKILLS_HOME}/.agents/.skill-lock.json"
    mkdir -p "${STAGED_SKILLS_HOME}/.agents/skills" || {
        echo "[ERROR] Failed to create staged skills directory" >&2
        cleanup_staged_skills
        return 1
    }

    local groups group name
    local skills_cli resolved_skills_cli stage_path
    local groups_root="${STAGED_SKILLS_ROOT}/groups" group_count=0
    local group_dir group_skills lane pid lane_pids="" lane_status index claim
    local duplicates
    local failed=false
    groups=$(jq -c '
        def install_source:
            (.source // "") as $source
            | (.sourceUrl // "") as $source_url
            | (.ref // "") as $ref
            | (.skillPath // "") as $skill_path
            | if .sourceType == "github" and
                 ($source_url | startswith("https://github.com/")) and
                 ($ref | length) > 0 and
                 ($skill_path | contains("/skills/"))
              then
                ($skill_path | split("/skills/")[0]) as $package_path
                | ($source_url | sub("\\.git$"; "")) +
                  "/tree/" + $ref + "/" + $package_path
              else
                $source
              end;
        [
            .skills | to_entries[] |
            {
                name: .key,
                source: .value.source,
                sourceUrl: (.value.sourceUrl // ""),
                installSource: (.value | install_source),
                installName: (.value.installName // .key),
                runtimeName: (.value.runtimeName // "")
            }
        ]
        | group_by([.installSource, .sourceUrl])[]
    ' "$SKILL_LOCK_REPO") || {
        cleanup_staged_skills
        echo "[ERROR] Invalid repository skill lock: $SKILL_LOCK_REPO" >&2
        return 1
    }

    if [ -n "$groups" ]; then
        skills_cli=$(command -v "$SKILLS_CLI") || {
            cleanup_staged_skills
            echo "[ERROR] Skills CLI not found: $SKILLS_CLI" >&2
            return 1
        }
        case "$skills_cli" in
        "${HOME}/.local/share/mise/shims/"*)
            resolved_skills_cli=$(mise which "$SKILLS_CLI" 2>/dev/null) || {
                cleanup_staged_skills
                echo "[ERROR] Skills CLI shim has no active tool: $SKILLS_CLI" >&2
                return 1
            }
            skills_cli="$resolved_skills_cli"
            ;;
        esac
        stage_path="$(stage_skill_path)"
    fi

    while IFS= read -r group; do
        [ -n "$group" ] || continue
        group_count=$((group_count + 1))
        { mkdir -p "${groups_root}/${group_count}" &&
            printf '%s\n' "$group" >"${groups_root}/${group_count}/group.json"; } || {
            echo "[ERROR] Failed to record skill source group ${group_count}" >&2
            cleanup_staged_skills
            return 1
        }
    done <<<"$groups"

    # Four lanes claim groups by creating a claim file with noclobber, which
    # Bash opens with O_EXCL: exactly one lane wins. Do not claim with mkdir:
    # uutils mkdir 0.10 (Ubuntu 26.04) succeeds when the directory exists.
    # A failed lane stops the others before their next group; all lanes
    # finish before anything is read.
    for lane in 1 2 3 4; do
        [ "$lane" -le "$group_count" ] || break
        (
            index=1
            while [ "$index" -le "$group_count" ]; do
                [ ! -e "${groups_root}/failed" ] || exit 1
                claim="${groups_root}/${index}/claimed"
                if (set -C && : >"$claim") 2>/dev/null; then
                    stage_skill_group "${groups_root}/${index}" "$skills_cli" \
                        "$stage_path" || {
                        : >"${groups_root}/failed"
                        exit 1
                    }
                fi
                index=$((index + 1))
            done
        ) >"${groups_root}/lane.${lane}.out" 2>&1 &
        lane_pids="${lane_pids} $!"
    done
    for pid in $lane_pids; do
        lane_status=0
        wait "$pid" || lane_status=$?
        if [ "$lane_status" -ne 0 ]; then
            failed=true
        fi
    done
    local seen_errors="${groups_root}/seen-errors" error_lines error_sig skipped_dups=0
    : >"$seen_errors"
    for lane in 1 2 3 4; do
        [ -f "${groups_root}/lane.${lane}.out" ] || continue
        [ -s "${groups_root}/lane.${lane}.out" ] || continue
        error_lines="$(grep -E '^    \| ' "${groups_root}/lane.${lane}.out" || true)"
        error_sig=""
        [ -z "$error_lines" ] || error_sig="$(printf '%s\n' "$error_lines" | cksum)"
        if [ -n "$error_sig" ] && grep -Fqx -- "$error_sig" "$seen_errors"; then
            skipped_dups=$((skipped_dups + 1))
            continue
        fi
        [ -z "$error_sig" ] || printf '%s\n' "$error_sig" >>"$seen_errors"
        cat "${groups_root}/lane.${lane}.out" >&2
    done
    if [ "$skipped_dups" -gt 0 ]; then
        echo "[INFO] Suppressed ${skipped_dups} duplicate skill staging failure(s) with identical tool output" >&2
    fi
    if [ "$failed" = true ] && [ ! -e "${groups_root}/failed" ]; then
        echo "[ERROR] Skill staging lane exited unexpectedly" >&2
    fi

    : >"${STAGED_SKILLS_ROOT}/group-locks"
    index=1
    while [ "$failed" = false ] && [ "$index" -le "$group_count" ]; do
        group_dir="${groups_root}/${index}"
        group_skills="${group_dir}/home/.agents/skills"
        while IFS= read -r name; do
            mv "${group_skills}/${name}" \
                "${STAGED_SKILLS_HOME}/.agents/skills/${name}" || {
                failed=true
                break
            }
        done <"${group_dir}/expected-skills"
        if [ -f "${group_dir}/home/.agents/.skill-lock.json" ]; then
            cat "${group_dir}/home/.agents/.skill-lock.json" \
                >>"${STAGED_SKILLS_ROOT}/group-locks" || failed=true
        fi
        index=$((index + 1))
    done

    if [ "$failed" = false ]; then
        duplicates="$(jq -rs '
            [.[].skills // {} | keys[]] | group_by(.)
            | map(select(length > 1) | .[0]) | join(", ")
        ' "${STAGED_SKILLS_ROOT}/group-locks")" || failed=true
    fi
    if [ "$failed" = false ] && [ -n "$duplicates" ]; then
        echo "[ERROR] Skill lock entries staged by more than one source: $duplicates" >&2
        failed=true
    fi
    if [ "$failed" = false ]; then
        jq -s '{skills: (map(.skills // {}) | add // {})}' \
            "${STAGED_SKILLS_ROOT}/group-locks" >"$STAGED_SKILL_LOCK" || {
            echo "[ERROR] Failed to merge staged skill locks" >&2
            failed=true
        }
    fi
    if [ "$failed" = true ]; then
        echo "[ERROR] Skill staging failed" >&2
        cleanup_staged_skills
        return 1
    fi

    local expected_inventory="${STAGED_SKILLS_ROOT}/expected-skills"
    local actual_inventory="${STAGED_SKILLS_ROOT}/actual-skills"
    jq -r '.skills | keys[]' "$SKILL_LOCK_REPO" |
        sort -u >"$expected_inventory" || {
        cleanup_staged_skills
        return 1
    }
    write_live_skill_names "${STAGED_SKILLS_HOME}/.agents/skills" \
        "$actual_inventory" || {
        cleanup_staged_skills
        return 1
    }
    if ! cmp -s "$expected_inventory" "$actual_inventory"; then
        echo "[ERROR] Staged skill inventory differs from repository lock" >&2
        diff -u "$expected_inventory" "$actual_inventory" >&2 || true
        cleanup_staged_skills
        return 1
    fi

    check_staged_skill_paths "$STAGED_SKILL_LOCK" || {
        cleanup_staged_skills
        return 1
    }

    if [ "${DOTFILES_UPDATE_MODE:-}" = sync ] && ! reuse_installed_skills; then
        cleanup_staged_skills
        return 1
    fi
    stage_skill_docs || {
        cleanup_staged_skills
        return 1
    }

    local merged_lock="${STAGED_SKILLS_ROOT}/skill-lock.json"
    merge_staged_skill_lock "$STAGED_SKILL_LOCK" "$merged_lock" || {
        cleanup_staged_skills
        echo "[ERROR] Failed to normalize staged skill lock" >&2
        return 1
    }
    mv "$merged_lock" "$STAGED_SKILL_LOCK" || {
        cleanup_staged_skills
        return 1
    }
}

cmd_skills_preflight() {
    stage_locked_skills || return 1
    cleanup_staged_skills
    log_info "All repository skills resolve from current upstream"
}

# Runtime directories are swapped as a unit. Carry unmanaged entries across
# unchanged, including Claude links and any docs only those skills reference.
preserve_skill_files() {
    local candidates="$1" names="$2" name root runtime target path
    [ -n "$names" ] || return 0
    while IFS='|' read -r runtime root; do
        case "$runtime" in
        Shared) target="$candidates/codex" ;;
        Claude) target="$candidates/claude" ;;
        Pi) pi_skills_link_current && continue; target="$candidates/codex" ;;
        esac
        while IFS= read -r name; do
            case "$name" in '' | . | .. | */*) return 1 ;; esac
            [ -e "$root/$name" ] || [ -L "$root/$name" ] || continue
            if [ -e "$target/$name" ] || [ -L "$target/$name" ]; then
                diff -qr "$root/$name" "$target/$name" >/dev/null || return 1
            else
                cp -a "$root/$name" "$target/" || return 1
            fi
        done <<<"$names"
    done < <(skill_runtime_rows)
    skill_doc_rows "$AGENT_SKILLS_DIR" "$names" >"$candidates/kept-docs" || return 1
    while IFS=$'\t' read -r name path; do
        [ -f "$AGENT_DOCS_DIR/$path" ] || continue
        [ ! -e "$candidates/docs/$path" ] || continue
        mkdir -p "$(dirname "$candidates/docs/$path")" || return 1
        cp -a "$AGENT_DOCS_DIR/$path" "$candidates/docs/$path" || return 1
    done <"$candidates/kept-docs"
}

prepare_skill_runtime_candidates() {
    local candidates_root="$1"
    local canonical_candidate="${candidates_root}/codex"
    mkdir -p "$canonical_candidate" || return 1
    if [ -d "${STAGED_SKILLS_HOME}/.agents/skills" ]; then
        cp -a "${STAGED_SKILLS_HOME}/.agents/skills/." \
            "$canonical_candidate/" || return 1
    fi

    cp -a "${STAGED_SKILLS_ROOT}/docs" "${candidates_root}/docs" || return 1
    ln -s "$AGENT_DOCS_DIR" "${candidates_root}/docs-claude" || return 1
    ln -s "$AGENT_DOCS_DIR" "${candidates_root}/docs-pi" || return 1

    local claude_candidate skill_path skill_name
    # A directory link follows external removals without leaving stale Pi entries.
    ln -s "$AGENT_SKILLS_DIR" "${candidates_root}/pi" || return 1
    # Claude keeps one symlink per skill. Pi keeps the directory link above.
    claude_candidate="${candidates_root}/claude"
    mkdir -p "$claude_candidate" || return 1
    for skill_path in "$canonical_candidate"/*; do
        [ -e "$skill_path" ] || [ -L "$skill_path" ] || continue
        skill_name="$(basename "$skill_path")"
        ln -s "${AGENT_SKILLS_DIR}/${skill_name}" \
            "${claude_candidate}/${skill_name}" || return 1
    done

    local disabled
    disabled="$(excluded_agent_elements skills)" || return 1
    preserve_skill_files "$candidates_root" "$disabled" || return 1

    # Rex installs separate stubs. Preserve each after building managed links.
    local runtime root target
    while IFS='|' read -r runtime root; do
        is_rex_stub "$root/rex" || continue
        target="$canonical_candidate/rex"
        case "$runtime" in
        Claude) target="$claude_candidate/rex" ;;
        Pi)
            pi_skills_link_current && continue
            # A standalone Pi directory will become a link to the shared store.
            if [ -d "$target" ] && diff -qr "$root/rex" "$target" >/dev/null; then
                continue
            fi
            ;;
        esac
        if [ -e "$target" ] || [ -L "$target" ]; then
            echo "[ERROR] Rex stub conflicts with another skill: $root/rex" >&2
            return 1
        fi
        cp -a "$root/rex" "$target" || return 1
    done < <(skill_runtime_rows)

    # The Claude app syncs account skills here. It is not a skill directory.
    local synced="$CLAUDE_SKILLS_DIR/synced"
    runtime_active claude && [ -d "$synced" ] && [ ! -L "$synced" ] &&
        [ ! -e "$synced/SKILL.md" ] || return 0
    if [ -e "$claude_candidate/synced" ] || [ -L "$claude_candidate/synced" ]; then
        echo "[ERROR] Claude synced skills conflict with another skill: $synced" >&2
        return 1
    fi
    cp -a "$synced" "$claude_candidate/synced"
}

prepare_staged_live_lock() {
    local target_lock="$1"
    if [ -f "$SKILL_LOCK_LIVE" ]; then
        jq -e -S -s --argjson keep "$(excluded_agent_json skills)" "$SKILL_LOCK_RUNTIME_FIELDS"'
            .[0] as $old | .[1] as $staged |
            $staged
            | .skills |= with_entries(
                .key as $key |
                ($old.skills[$key] // null) as $previous |
                ($previous // {} | runtime_fields) as $runtime |
                .value = (
                    if $previous != null and
                       $previous.skillFolderHash == .value.skillFolderHash
                    then
                        $runtime * (
                            .value |
                            del(.installedAt, .updatedAt, .pluginName)
                        )
                    else
                        $runtime * .value
                    end
                )
            )
            | .skills += ($old.skills // {} | with_entries(
                select(.key as $key | $keep | index($key))))
            | . + ($old | del(.skills, .dismissed))
        ' "$SKILL_LOCK_LIVE" "$STAGED_SKILL_LOCK" >"$target_lock"
    else
        cp "$STAGED_SKILL_LOCK" "$target_lock"
    fi
}

pi_skills_link_current() {
    [ -L "$PI_SKILLS_DIR" ] && [ "$(readlink "$PI_SKILLS_DIR")" = "$AGENT_SKILLS_DIR" ]
}

# Succeed when each target of skill_apply_rows already matches its
# candidate. The applied lock only records a result, so it never differs.
staged_skills_match_live() {
    local candidates_root="$1" label candidate target
    while IFS='|' read -r label candidate target; do
        case "$label" in
        codex | claude)
            [ -d "$target" ] &&
                diff -qr "$candidate" "$target" >/dev/null 2>&1
            ;;
        docs)
            [ -d "$target" ] && [ ! -L "$target" ] &&
                diff -qr "$candidate" "$target" >/dev/null 2>&1
            ;;
        pi | docs-claude | docs-pi)
            [ -L "$target" ] &&
                [ "$(readlink "$target")" = "$(readlink "$candidate")" ]
            ;;
        skill-lock)
            [ -f "$target" ] && cmp -s "$candidate" "$target"
            ;;
        esac || return 1
    done < <(skill_apply_rows "$candidates_root")
}

apply_staged_skills() {
    [ -n "$STAGED_SKILLS_ROOT" ] && [ -d "$STAGED_SKILLS_ROOT" ] || {
        echo "[ERROR] No staged skills available to apply" >&2
        return 1
    }

    local candidates_root="${STAGED_SKILLS_ROOT}/candidates"
    prepare_skill_runtime_candidates "$candidates_root" || return 1
    prepare_staged_live_lock "${STAGED_SKILLS_ROOT}/live-lock.json" || {
        echo "[ERROR] Failed to prepare staged live skill lock" >&2
        return 1
    }
    normalize_skill_lock "${STAGED_SKILLS_ROOT}/live-lock.json" \
        >"${STAGED_SKILLS_ROOT}/applied-lock.json" || return 1
    if staged_skills_match_live "$candidates_root"; then
        local applied_tmp
        if ! cmp -s "${STAGED_SKILLS_ROOT}/applied-lock.json" "$APPLIED_SKILL_LOCK"; then
            [ ! -d "$APPLIED_SKILL_LOCK" ] || return 1
            applied_tmp="$(mktemp "${APPLIED_SKILL_LOCK}.XXXXXX")" || return 1
            if ! cp "${STAGED_SKILLS_ROOT}/applied-lock.json" "$applied_tmp" ||
                ! mv "$applied_tmp" "$APPLIED_SKILL_LOCK"; then
                rm -f "$applied_tmp"
                return 1
            fi
        fi
        log_info "Runtime skills already match current upstream"
        return 0
    fi

    # Record concrete added, updated, or removed skills before swapping live state.
    local -a changed_skills=()
    if [ -n "${DOTFILES_OPERATION_CHANGES:-}" ]; then
        local staged_codex="${candidates_root}/codex" skill_dir skill_name
        if [ -d "$staged_codex" ]; then
            for skill_dir in "$staged_codex"/*; do
                [ -e "$skill_dir" ] || continue
                skill_name="$(basename "$skill_dir")"
                if [ ! -e "${AGENT_SKILLS_DIR}/${skill_name}" ] ||
                    ! diff -qr "$skill_dir" "${AGENT_SKILLS_DIR}/${skill_name}" >/dev/null 2>&1; then
                    changed_skills+=("$skill_name")
                fi
            done
        fi
        if [ -d "$AGENT_SKILLS_DIR" ]; then
            for skill_dir in "$AGENT_SKILLS_DIR"/*; do
                [ -e "$skill_dir" ] || continue
                skill_name="$(basename "$skill_dir")"
                if [ ! -e "${staged_codex}/${skill_name}" ]; then
                    changed_skills+=("${skill_name} (removed)")
                fi
            done
        fi
    fi

    local backup_root
    mkdir -p "${HOME}/.dotfiles-backup" || return 1
    backup_root="$(mktemp -d "${HOME}/.dotfiles-backup/skill-sync.XXXXXX")" || {
        echo "[ERROR] Failed to create skill backup directory" >&2
        return 1
    }

    local -a labels=() targets=() candidates=()
    local label source_candidate target prepared
    while IFS='|' read -r label source_candidate target; do
        prepared="${backup_root}/next-${label}"
        cp -a "$source_candidate" "$prepared" || {
            echo "[ERROR] Failed to prepare atomic skill replacement" >&2
            rm -rf "$backup_root"
            return 1
        }
        labels+=("$label")
        targets+=("$target")
        candidates+=("$prepared")
    done < <(skill_apply_rows "$candidates_root")

    SKILL_TX_TARGETS=()
    SKILL_TX_BACKUPS=()
    SKILL_TX_HAD_ORIGINAL=()
    local index candidate backup had_original

    for index in "${!targets[@]}"; do
        target="${targets[$index]}"
        candidate="${candidates[$index]}"
        backup="${backup_root}/${labels[$index]}"
        had_original=false
        mkdir -p "$(dirname "$target")" || {
            rollback_skill_transaction
            return 1
        }
        if [ -e "$target" ] || [ -L "$target" ]; then
            mv "$target" "$backup" || {
                echo "[ERROR] Failed to back up skill target: $target" >&2
                rollback_skill_transaction
                return 1
            }
            had_original=true
        fi
        SKILL_TX_TARGETS+=("$target")
        SKILL_TX_BACKUPS+=("$backup")
        SKILL_TX_HAD_ORIGINAL+=("$had_original")
        if ! mv "$candidate" "$target"; then
            echo "[ERROR] Failed to apply staged skill target: $target" >&2
            rollback_skill_transaction || {
                echo "[ERROR] Skill rollback incomplete; backup retained at $backup_root" >&2
            }
            return 1
        fi
    done

    local changed_skill
    for changed_skill in ${changed_skills[@]+"${changed_skills[@]}"}; do
        operation_record_change skills "$changed_skill"
    done
    log_info "Applied current skills; previous state backed up at $backup_root"
}

rollback_skill_transaction() {
    local count="${#SKILL_TX_TARGETS[@]}"
    local index target backup had_original failed=false

    for ((index = count - 1; index >= 0; index--)); do
        target="${SKILL_TX_TARGETS[$index]}"
        backup="${SKILL_TX_BACKUPS[$index]}"
        had_original="${SKILL_TX_HAD_ORIGINAL[$index]}"
        rm -rf "$target" || failed=true
        if [ "$had_original" = true ]; then
            mv "$backup" "$target" || {
                echo "[ERROR] Failed to roll back skill target: $target" >&2
                failed=true
            }
        fi
    done
    [ "$failed" = false ]
}
