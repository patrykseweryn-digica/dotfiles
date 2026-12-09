# Dotfiles

Installs and verifies shell, editor, application, and agent configuration on
Linux and macOS machines.

## Language

### Install tree

**install tree**:
The single hierarchy of every **branch** and **element** this repository can
install or configure on a machine.

**branch**:
A grouping node in the **install tree** whose children are nested **branches**
or **elements**. A top-level **branch** is an install group.
_Avoid_: class, profile, legacy group

**element**:
A leaf node in the **install tree** that represents one concrete tool, managed
link, application, skill, plugin, MCP server, or setup unit.

**path**:
The slash-separated address of a **branch** or **element** in the
**install tree**, such as `agents/mcp/exa`.
_Avoid_: install tree path

**required**:
A **branch** or **element** that stays active on every machine, cannot be
excluded, and is never stored in a **selection**.

**condition**:
A machine fact (`screen`, `sudo`, `darwin`, or `linux`) that a **branch** or
**element** needs in order to apply. Unmet **conditions** produce a **SKIP**.

**dependency**:
A requirement from one **path** to another active **path** (`requires`). An
inactive target produces a **SKIP**.

**selection**:
A machine's local list of included and excluded **paths** (`-<path>`), where
the most specific **path** wins and **required** nodes are always active.

### Plan and sync outcomes

**NOT RUN**:
Sync outcome for a phase whose prerequisite phase failed, naming the failed
prerequisite.

**SKIP**:
Plan outcome for an intentionally omitted action, naming the **path** and
reason (unselected, unmet **condition**, or unmet **dependency**). **SKIP**
does not fail `status`, `sync`, or `upgrade`.
