# Dotfiles

Installs and verifies shell, editor, and agent configuration on Linux and
macOS machines.

## Language

**desktop**:
Optional install group for graphical settings on Linux and macOS, such as
fonts and editor configuration. The vision treats macOS application
installation as a separate choice; the current installer still bundles it.

**install tree path**:
Slash-separated name of a node in `config/install-tree.toml`, such as
`agents/mcp/exa`. A top-level node is an install group.

**selection**:
Machine-local list of selected and excluded **install tree paths** in
`DOTFILES_SELECTION`. `-<path>` excludes a path; the most specific path wins.
Required nodes are always selected and never stored.

**NOT RUN**:
Sync result for a phase whose prerequisite phase failed. The row states the
failed prerequisite. The sync result is `FAIL`.

**SKIP**:
Plan result for an intentionally omitted action. The row states the reason.
**SKIP** does not fail machine or sync.
