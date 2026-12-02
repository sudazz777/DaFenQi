"""Combine the two legacy release indexes for the shared public update check."""

import argparse
import json
from pathlib import Path


def build_catalog(manager_index: Path, plugin_index: Path):
    manager = json.loads(manager_index.read_text(encoding="utf-8"))
    plugins = json.loads(plugin_index.read_text(encoding="utf-8"))
    if manager.get("schema") != 1 or plugins.get("schema") != 1:
        raise ValueError("版本清单格式不兼容")
    catalog = {"schema": 1, "manager": manager, "plugins": plugins["plugins"]}
    manager_index.with_name("version.json").write_text(
        json.dumps(catalog, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manager_index", type=Path)
    parser.add_argument("plugin_index", type=Path)
    args = parser.parse_args()
    build_catalog(args.manager_index, args.plugin_index)
