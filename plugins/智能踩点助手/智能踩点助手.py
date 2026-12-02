# AutoBeat managed Resolve launcher v1
"""Launch the independent AutoBeat runtime from Resolve's Workspace menu."""

import os
from pathlib import Path
import subprocess


def launch():
    root = Path.home() / "Library/Application Support/AutoBeat"
    code = (root / "current/app").resolve()
    bundle = code / "AutoBeat.app"
    entry = code / "start.py"
    if not (bundle / "Contents/MacOS/AutoBeat").is_file() or not entry.is_file():
        subprocess.Popen(["/usr/bin/osascript", "-e",
                          'display dialog "请先运行智能踩点助手的一键安装程序。" with title "智能踩点助手" buttons {"好"}'])
        return

    environment = os.environ.copy()
    for inherited in ("PYTHONHOME", "PYTHONPATH", "VIRTUAL_ENV", "QT_PLUGIN_PATH",
                      "QT_QPA_PLATFORM_PLUGIN_PATH", "QML2_IMPORT_PATH",
                      "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH"):
        environment.pop(inherited, None)
    with (root / "launcher.log").open("ab") as stream:
        subprocess.Popen(["/usr/bin/open", "-a", str(bundle), "--args", "-E", "-B", str(entry)],
                         env=environment,
                         stdin=subprocess.DEVNULL, stdout=stream, stderr=stream, start_new_session=True,
                         close_fds=True)


launch()
