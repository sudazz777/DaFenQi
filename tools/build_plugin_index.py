"""Build independent plugin packages' integrity index for the Mac manager."""
import hashlib
import json

from plugin_packages import ROOT, manifests, script_source


def sha(data):
    return hashlib.sha256(data).hexdigest()


def build():
    entries = manifests()
    for plugin in entries:
        plugin["sha256"] = sha((ROOT / "dist" / plugin["package"]).read_bytes())
        plugin["entrySha256"] = sha(script_source(plugin["entry"]))
    (ROOT / "dist/plugin-index.json").write_text(
        json.dumps({"schema": 1, "plugins": entries}, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )


if __name__ == "__main__":
    build()
