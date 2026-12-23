"""Entry point for the interactive just and make menus."""

import sys

from task_menu import run_menu

if __name__ == "__main__":
    sys.exit(run_menu(sys.argv[1], sys.argv[2]))
