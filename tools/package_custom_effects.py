"""Package each effect's template and its optional Fuse into one managed collection."""
import shlex
from zipfile import ZipFile

from package_srt_macos import add_file
from plugin_packages import PLUGINS, ROOT, manifests, script_source


def build():
    plugin = next(item for item in manifests() if item["id"] == "custom-effects")
    here = PLUGINS / plugin["name"]
    base = plugin["id"] + "/"
    command = (here / "install.command.in").read_text(encoding="utf-8")
    files = {}
    category = "Templates/Edit/Effects/SEN"
    targets = {".fuse": "Fuses", ".setting": category, ".png": category}
    for folder in sorted((here / "effects").iterdir()):
        if not folder.is_dir():
            continue
        if not any(folder.glob("*.setting")):
            raise ValueError(f"{folder.name} 缺少特效模板")
        for path in sorted(folder.iterdir()):
            if path.suffix not in targets:
                continue
            if path.name in files or path.is_symlink() or not path.is_file():
                raise ValueError(f"请检查重名或无效的特效资源 {path}")
            files[path.name] = (targets[path.suffix], path.read_bytes())
    if not files:
        raise ValueError("自制特效目录为空")
    files[plugin["entry"]] = ("Scripts/Utility", script_source(plugin["entry"]))
    paths = " ".join(shlex.quote(f"{dest}/{name}") for name, (dest, _) in files.items())
    dest = ROOT / "dist" / plugin["package"]
    dest.parent.mkdir(exist_ok=True)
    with ZipFile(dest, "w") as archive:
        for name, (_, data) in files.items():
            add_file(archive, base + name, data)
        add_file(archive, base + "使用说明.txt", (here / "使用说明.txt").read_bytes())
        for action in ("install", "uninstall"):
            launcher = command.replace("@ACTION@", action).replace("@PATHS@", paths)
            add_file(archive, base + plugin[action], launcher.encode(), 0o755)


if __name__ == "__main__":
    build()
