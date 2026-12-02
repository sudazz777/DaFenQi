"""Start the Qt window inside the macOS accessory application."""

import os
from pathlib import Path
import sys


def launch():
    code = Path(__file__).resolve().parent
    root = code.parent.parent
    os.chdir(code)
    os.environ["AUTOBEAT_HOME"] = str(root)
    with (root / "launcher.log").open("ab") as stream:
        os.dup2(stream.fileno(), 1)
        os.dup2(stream.fileno(), 2)

    from autobeat.app import main

    return main()


if __name__ == "__main__":
    sys.exit(launch())
