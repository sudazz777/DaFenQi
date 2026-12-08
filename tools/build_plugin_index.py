"""Build independent plugin packages' integrity index for the Mac manager."""
import hashlib
from io import BytesIO
import json
from zipfile import ZipFile

from build_update_catalog import build_catalog
from plugin_packages import ROOT, manifests, script_source


def sha(data):
    return hashlib.sha256(data).hexdigest()


def build():
    entries = manifests()
    for plugin in entries:
        payload = (ROOT / "dist" / plugin["package"]).read_bytes()
        source = script_source(plugin["entry"])
        with ZipFile(BytesIO(payload)) as package:
            launcher = next(path for path in package.namelist() if path.endswith("/" + plugin["entry"]))
            if package.read(launcher) != source:
                raise ValueError(f"{plugin['name']} 的安装包与源码不一致，请重新打包")
            if plugin["id"] == "smart-beat" and plugin["runtime"] == "desktop-python":
                version_file = next(path for path in package.namelist() if path.endswith("/autobeat/__init__.py"))
                marker = f'__version__ = "{plugin["version"]}"'.encode()
                if marker not in package.read(version_file).splitlines():
                    raise ValueError(f"{plugin['name']} 的安装包版本号与插件清单不一致")
        if plugin["runtime"] != "desktop-python":
            marker = f"DaFenQi Plugin Version: {plugin['version']}".encode()
            if source.splitlines()[0] not in (b"# " + marker, b"-- " + marker):
                raise ValueError(f"{plugin['name']} 的脚本版本号与插件清单不一致")
        plugin["sha256"] = sha(payload)
        plugin["packageBytes"] = len(payload)
        plugin["entrySha256"] = sha(source)
    index = ROOT / "dist/plugin-index.json"
    index.write_text(
        json.dumps({"schema": 1, "plugins": entries}, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    manager_index = index.with_name("manager-index.json")
    if manager_index.is_file():
        build_catalog(manager_index, index)


if __name__ == "__main__":
    build()
