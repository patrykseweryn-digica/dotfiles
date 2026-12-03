#!/bin/bash
# Check the install tree through its public commands:
#   - `install-tree.py json` gives jq the tree, with derived skill paths;
#   - `install-tree.py check` passes on this checkout and fails on fixture
#     checkouts where an inventory entry has no tree node, or a tree node has
#     no inventory entry;
#   - `install-tree.py resolve` returns every path with typed state, reason,
#     and branch counts, and rejects invalid selections;
#   - `make groups` on a fixture selects an element added to a selected
#     branch.
set -eu -o pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

install_tree() {
    uv run --quiet --no-project --script \
        "${DOTFILES_DIR}/scripts/install-tree.py" "$@"
}

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
# Name the failed line; a failed command alone ends the script silently.
trap 'echo "[ERROR] smoke-install-tree.sh line ${LINENO} failed" >&2' ERR

# The real tree converts to JSON that jq reads.
install_tree json >"${tmp_dir}/tree.json"
node_field() {
    jq -er --arg path "$1" \
        ".nodes[] | select(.path == \$path) | $2" "${tmp_dir}/tree.json"
}
# The lock owns skill membership: read the pstack skills from it.
pstack_skills="$(jq -r '.skills | to_entries[]
    | select(.value.skillPath | startswith("harness/pstack/")) | .key' \
    "${DOTFILES_DIR}/.agents/skill-lock.json")"
[ -n "$pstack_skills" ] || fail "the skill lock must list pstack skills"
for skill in $pstack_skills; do
    [ "$(node_field "agents/skills/pstack/${skill}" .skill)" = "$skill" ] ||
        fail "pstack skill ${skill} must resolve to agents/skills/pstack/${skill}"
done
[ "$(node_field shell/zsh .required)" = true ] ||
    fail "shell/zsh must be required"

install_tree check >/dev/null || fail "check must pass on this checkout"

# Managed links manifest matches the install tree and prints nothing on match.
generate_check_out="$(install_tree generate links --check)" ||
    fail "generate links --check must pass on this checkout"
[ -z "$generate_check_out" ] ||
    fail "generate links --check must print nothing on match: ${generate_check_out}"
generated_links="$(install_tree generate links)" ||
    fail "generate links failed on this checkout"
grep -qF 'shell/terminal/ghostty|darwin|config/ghostty/config.ghostty|' <<<"$generated_links" ||
    fail "generate links must keep the macOS Ghostty link"
if grep -qF '|linux|config/ghostty/config.ghostty|' <<<"$generated_links"; then
    fail "generate links must omit the Linux Ghostty link"
fi

# Resolve every node once through the public JSON boundary.
DOTFILES_PLATFORM=linux DOTFILES_SCREEN=no HAS_SUDO=false \
    install_tree resolve \
    --selection 'agents,-agents/tools/gnhf' --env-file fixture.env \
    >"${tmp_dir}/resolved.json"
jq -e --slurpfile tree "${tmp_dir}/tree.json" '
    .selection == "agents,-agents/tools/gnhf"
    and .facts == {screen: false, sudo: false, platform: "linux"}
    and ([.nodes[].path] == [$tree[0].nodes[].path])
    and all(.nodes[];
        (.state | IN("selected", "not_selected", "condition_unmet",
            "dependency_unmet"))
        and (.reason | type == "string")
        and (if .state == "selected" then .reason == ""
            elif .state == "not_selected" then .reason == "not selected"
            elif .state == "condition_unmet" then .reason != ""
            else .reason | startswith("requires ") end)
        and (.chosen_elements | type == "number")
        and (.total_elements | type == "number"))
' "${tmp_dir}/resolved.json" >/dev/null ||
    fail "resolve must return every typed node, facts, reason and branch count"
jq -e '
    .nodes[] | select(.path == "agents/tools/gnhf")
    | .state == "not_selected" and .reason == "not selected"
        and .chosen_elements == 0 and .total_elements == 0
' "${tmp_dir}/resolved.json" >/dev/null ||
    fail "resolve did not exclude agents/tools/gnhf"
jq -e '
    .nodes[] | select(.path == "agents")
    | .state == "selected"
        and .chosen_elements + 1 == .total_elements
' "${tmp_dir}/resolved.json" >/dev/null ||
    fail "resolve did not return the partial agents branch counts"
jq -e '
    .nodes[] | select(.path == "shell/terminal")
    | .state == "condition_unmet" and .reason == "needs a screen"
' "${tmp_dir}/resolved.json" >/dev/null ||
    fail "resolve did not return the unmet screen condition"
jq -e '
    .nodes[] | select(.path == "cli/utils/gnupg")
    | .admin_command as $cmd
    | .state == "condition_unmet"
        and ($cmd | type == "string" and startswith("sudo "))
        and (.reason | contains("needs sudo") and contains($cmd))
' "${tmp_dir}/resolved.json" >/dev/null ||
    fail "resolve did not return admin_command for Linux gnupg without sudo"
jq -e '
    .nodes[] | select(.path == "cli/utils/xclip")
    | .admin_command as $cmd
    | .state == "condition_unmet"
        and ($cmd | type == "string" and startswith("sudo "))
        and (.reason | contains("needs sudo") and contains($cmd))
' "${tmp_dir}/resolved.json" >/dev/null ||
    fail "resolve did not return admin_command for Linux xclip without sudo"

DOTFILES_PLATFORM=darwin DOTFILES_SCREEN=yes HAS_SUDO=false \
    install_tree resolve --selection '' \
    >"${tmp_dir}/darwin.json"
jq -e '
    (.nodes[] | select(.path == "cli/utils/gnupg") | .state == "selected")
    and (.nodes[] | select(.path == "cli/utils/xclip")
        | .state == "condition_unmet" and .reason == "Linux only"
            and (has("admin_command") | not))
    and (.nodes[] | select(.path == "shell/terminal/gnome-terminal")
        | .state == "condition_unmet" and .reason == "Linux only")
' "${tmp_dir}/darwin.json" >/dev/null ||
    fail "resolve did not enforce Darwin conditions cleanly"

DOTFILES_PLATFORM=linux DOTFILES_SCREEN=yes HAS_SUDO=true \
    install_tree resolve --selection editors/vscode \
    >"${tmp_dir}/dependency.json"
jq -e '
    .nodes[] | select(.path == "editors/vscode/extensions")
    | .state == "dependency_unmet" and .reason == "requires apps/dev/vscode"
' "${tmp_dir}/dependency.json" >/dev/null ||
    fail "resolve did not return the unmet VS Code dependency"

expect_resolve_error() {
    local selection="$1" expected="$2" output
    if output="$(install_tree resolve --selection "$selection" 2>&1)"; then
        fail "resolve must reject ${selection}"
    fi
    [[ "$output" == "[ERROR]"* ]] ||
        fail "resolve error must start with [ERROR]: ${output}"
    grep -qF -- "$expected" <<<"$output" ||
        fail "resolve error must name ${expected}: ${output}"
}
expect_resolve_error ghost/path ghost/path
expect_resolve_error -shell/zsh shell/zsh

# Every selection-taking command accepts a leading exclusion value.
install_tree select --selection -agents/tools/gnhf >/dev/null ||
    fail "select must accept a leading exclusion"

# Copy the checkout files that Git sees once; each case gets a fresh copy.
# Use only portable cp options: CI runs this on macOS with BSD tools.
# Skip deleted files and directories such as submodules; keep symlinks.
base="${tmp_dir}/base"
mkdir -p "$base"
while IFS= read -r -d '' path; do
    source_path="${DOTFILES_DIR}/${path}"
    if [ ! -L "$source_path" ] && [ ! -f "$source_path" ]; then
        continue
    fi
    mkdir -p "${base}/$(dirname "$path")"
    cp -P "$source_path" "${base}/${path}"
done < <(git -C "$DOTFILES_DIR" ls-files -z --cached --others --exclude-standard)
fixture=""
new_fixture() {
    fixture="${tmp_dir}/case-$1"
    cp -a "$base" "$fixture"
}

# Run check on the fixture; it must exit 1 and print the expected error.
expect_error() {
    local expected="$1" output status=0
    output="$(install_tree check --root "$fixture" 2>&1)" || status=$?
    [ "$status" -eq 1 ] ||
        fail "check must exit 1 (got ${status}) with: ${expected}"
    grep -qF -- "$expected" <<<"$output" ||
        fail "check must print: ${expected}"$'\n'"Output:"$'\n'"${output}"
}

# Edit a JSON inventory of the fixture with a jq filter.
edit_json() {
    jq "$2" "${fixture}/$1" >"${fixture}/$1.new"
    mv "${fixture}/$1.new" "${fixture}/$1"
}

new_fixture tool-without-node
edit_json .agents/tool-versions.json \
    '.tools += [{name: "fixture-tool", scope: "core", group: "core"}]'
expect_error 'tool "fixture-tool" has no tree node'

# Append TOML to the fixture tree.
add_tree() {
    printf '\n%s\n' "$1" >>"${fixture}/config/install-tree.toml"
}

new_fixture tool-node-without-entry
add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["ghost-tool"]'
expect_error 'cli/utils/ghost: tool "ghost-tool" has no inventory entry'

new_fixture link-without-node
printf '%s\n' 'cli/utils/fixture|all|config/fixture|.config/fixture' \
    >>"${fixture}/config/managed-links.tsv"
expect_error 'managed link "config/fixture" has no tree node'

# test_generate_links_check_fails_on_drift
new_fixture links-drift
grep -Fv '|.aliases|' "${fixture}/config/managed-links.tsv" \
    >"${fixture}/config/managed-links.tsv.new"
mv "${fixture}/config/managed-links.tsv.new" "${fixture}/config/managed-links.tsv"
if drift_out="$(install_tree generate links --check --root "$fixture" 2>&1)"; then
    fail "generate links --check must fail when a declared link is missing"
fi
[[ "$drift_out" == "[ERROR]"* ]] ||
    fail "generate links drift error must start with [ERROR]: ${drift_out}"
grep -qF -- 'drifted' <<<"$drift_out" ||
    fail "generate links drift error must report drift: ${drift_out}"
grep -qF -- '.aliases' <<<"$drift_out" ||
    fail "generate links drift error must name the missing link: ${drift_out}"
install_tree generate links --root "$fixture" >"${fixture}/config/managed-links.tsv"
install_tree generate links --check --root "$fixture" >/dev/null ||
    fail "regenerated managed links must pass generate links --check"

new_fixture link-node-without-entry
add_tree '["cli/utils/ghost"]
label = "Ghost"
links = ["config/ghost"]'
expect_error 'cli/utils/ghost: managed link "config/ghost" has no inventory entry'

new_fixture app-without-node
printf '%s\n' 'cask "fixture-app"' >>"${fixture}/Brewfile"
expect_error 'macOS application "fixture-app" has no tree node'

new_fixture app-node-without-entry
add_tree '["apps/media/ghost"]
label = "Ghost"
casks = ["ghost-app"]'
expect_error 'apps/media/ghost: macOS application "ghost-app" has no inventory entry'

new_fixture file-node-without-file
add_tree '["cli/utils/ghost"]
label = "Ghost"
files = ["bootstrap.d/ghost.sh"]'
expect_error 'cli/utils/ghost: file "bootstrap.d/ghost.sh" does not exist'

new_fixture element-without-entry
add_tree '["cli/utils/ghost"]
label = "Ghost"'
expect_error 'cli/utils/ghost: element has no inventory entry'

new_fixture skill-without-author
edit_json .agents/skill-lock.json '.skills["fixture-skill"] = {
    skillPath: "skills/fixture-skill/SKILL.md", source: "fixture-owner/skills",
    sourceType: "github",
    sourceUrl: "https://github.com/fixture-owner/skills.git"}'
expect_error 'skill "fixture-skill" has no tree node: declare agents/skills/fixture-owner'

# Remove every skill of the GitHub account of the first skill outside harness/.
author="$(jq -r '[.skills[] | select(.skillPath | startswith("harness/") | not)]
    | first | .source | split("/") | first' "${base}/.agents/skill-lock.json")"
new_fixture author-without-skills
edit_json .agents/skill-lock.json "
    .skills |= with_entries(select(.value.source | startswith(\"${author}/\") | not))"
expect_error "agents/skills/${author}: no skill has this author"

new_fixture plugin-without-marketplace
edit_json .agents/plugin-manifest.json \
    '.plugins["fixture-plugin"] = {claude: "fixture-plugin@fixture-market"}'
expect_error 'plugin "fixture-plugin" has no tree node: declare agents/plugins/fixture-market'

# Remove every plugin of the marketplace of the first Codex plugin.
marketplace="$(jq -r '.codexPlugins[0] | split("@") | last' \
    "${base}/.agents/plugin-manifest.json")"
new_fixture marketplace-without-plugins
edit_json .agents/plugin-manifest.json "
    .codexPlugins |= map(select(endswith(\"@${marketplace}\") | not))
    | .plugins |= with_entries(select(
        (.value.claude // \"\") | endswith(\"@${marketplace}\") | not))"
expect_error "agents/plugins/${marketplace}: no plugin has this marketplace"

server="$(jq -r 'keys | first' "${base}/.agents/mcp-servers.json")"
new_fixture mcp-without-branch
# BSD sed has no GNU-style -i; write a new file instead.
sed '/^\["agents\/mcp"\]$/,/^$/d' "${fixture}/config/install-tree.toml" \
    >"${fixture}/tree.toml"
mv "${fixture}/tree.toml" "${fixture}/config/install-tree.toml"
expect_error "MCP server \"${server}\" has no tree node"

new_fixture node-below-derived-branch
add_tree '["agents/mcp/ghost"]
label = "Ghost"'
expect_error 'agents/mcp/ghost: declare nothing below agents/mcp'

new_fixture two-mcp-branches
add_tree '["dev/mcp"]
label = "Ghost"
derive = "mcp"'
expect_error 'derive "mcp" has more than one branch: agents/mcp, dev/mcp'

# test_missing_dependency_path_in_tree_fails_check
new_fixture dependency-without-node
add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["jq"]
requires = ["agents/harness/ghost"]'
expect_error 'cli/utils/ghost: requires "agents/harness/ghost", which is not a tree node'

new_fixture tool-with-two-nodes
add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["jq"]'
expect_error 'tool "jq" has more than one tree node: cli/utils/jq, cli/utils/ghost'

new_fixture unknown-condition
add_tree '["cli/utils/ghost"]
label = "Ghost"
tools = ["fixture-tool"]
conditions = ["gpu"]'
expect_error 'cli/utils/ghost: unknown condition "gpu"'
if output="$(install_tree resolve --root "$fixture" --selection '' 2>&1)"; then
    fail "resolve must reject an invalid tree"
fi
[[ "$output" == "[ERROR]"* ]] ||
    fail "invalid tree error must start with [ERROR]: ${output}"
grep -qF -- 'cli/utils/ghost: unknown condition "gpu"' <<<"$output" ||
    fail "resolve must name the invalid tree condition: ${output}"

new_fixture unknown-key
add_tree '["cli/utils/ghost"]
label = "Ghost"
tool = "jq"'
expect_error 'cli/utils/ghost: unknown key "tool"'

new_fixture invalid-skill-lock-shape
edit_json .agents/skill-lock.json '.skills = []'
expect_error '.agents/skill-lock.json: invalid JSON structure'

new_fixture invalid-tool-inventory-shape
edit_json .agents/tool-versions.json '.tools = {}'
expect_error '.agents/tool-versions.json: invalid JSON structure'

new_fixture parent-after-child
add_tree '["ghost/child"]
label = "Child"
tools = ["fixture-tool"]

["ghost"]
label = "Ghost"'
expect_error 'ghost/child: declare the parent "ghost" first'

# A selected branch also selects an element added to it later: the stored
# selection does not change. Drive the fixture checkout's public command.
new_fixture future-element
add_tree '["dev/lint/ghost"]
label = "Ghost linter"
files = ["README.md"]'
printf '%s\n' 'DOTFILES_SELECTION=dev/lint,-dev/lint/shellcheck' \
    >"${tmp_dir}/future.env"
output="$(DOTFILES_ENV_FILE="${tmp_dir}/future.env" DOTFILES_RUNNER=make \
    make --no-print-directory -C "$fixture" groups 2>&1)" ||
    fail "make groups failed on the fixture: ${output}"
grep -Eq '^    ✓     dev/lint/ghost +Ghost linter$' <<<"$output" ||
    fail "a new element of a selected branch is not selected:"$'\n'"${output}"
grep -Eq '^    ○     dev/lint/shellcheck +ShellCheck$' <<<"$output" ||
    fail "the exclusion next to a new element was lost:"$'\n'"${output}"

echo "[OK] Install tree converts to JSON and matches the inventories."
