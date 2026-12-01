"""Canonical plugin manifests and source used to build the independent ZIPs."""

import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PLUGINS = ROOT / "plugins"


def manifests():
    return [json.loads(path.read_text(encoding="utf-8")) for path in sorted(PLUGINS.glob("*/plugin.json"))]


def script_source(filename):
    plugin = next(item for item in manifests() if item["entry"] == filename)
    source = (PLUGINS / plugin["id"] / filename).read_bytes()
    if plugin["id"] == "subtitle-search":
        helper = (ROOT / "shared/lua/subtitle_support.lua").read_bytes()
        source = source.replace(b"-- @DAFENQI_SUBTITLE_SUPPORT@\n", helper)
    return source
