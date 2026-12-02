"""Regenerate the checked-in Finder layout with ds-store (packaging uses the result offline)."""

import argparse
from pathlib import Path

from ds_store import DSStore


def build(path):
    width, height = 680, 400
    center = (width // 2, height // 2 - 20)
    with DSStore.open(str(path), "w+") as layout:
        window = layout["."]
        window["vSrn"] = ("long", 1)
        window["icvl"] = ("type", b"icnv")
        window["bwsp"] = {
            "WindowBounds": f"{{{{240, 180}}, {{{width}, {height}}}}}",
            "ShowSidebar": False,
            "ContainerShowSidebar": False,
            "ShowToolbar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowPathbar": False,
        }
        window["icvp"] = {
            "viewOptionsVersion": 1,
            "backgroundType": 0,
            "backgroundColorRed": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorBlue": 1.0,
            "arrangeBy": "none",
            "iconSize": 112.0,
            "textSize": 13.0,
            "axTextSize": 14.0,
            "labelOnBottom": True,
            "showIconPreview": True,
            "showItemInfo": False,
            "gridSpacing": 100.0,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "scrollPositionX": 0.0,
            "scrollPositionY": 0.0,
        }
        layout["达芬奇插件管理.app"]["Iloc"] = (center[0] - 115, center[1])
        layout["Applications"]["Iloc"] = (center[0] + 115, center[1])


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path, nargs="?", default=root / "manager/FinderLayout.dsstore")
    build(parser.parse_args().path)
