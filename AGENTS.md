# 仓库协作约定

- 用户要求后续默认直接在仓库默认分支 `main` 上更新和发布，不另建 `codex/*` 分支或 PR，除非用户另有要求。
- 安装包放在 `main` 的 `dist/`，只通过仓库首页 README 的下载直达链接提供下载。后续版本直接更新 `dist/` 中的 ZIP，不创建 GitHub Releases。
- 修改优化媒体检测安装包内文件后，运行 `python3 tools/package_macos.py dist/DaFenQi-macOS.zip`。更新 SRT 插件后，运行 `python3 tools/package_srt_macos.py dist`。任一插件脚本或全量安装工具变化时，同时运行 `python3 tools/package_all_macos.py dist/DaFenQi-All-macOS.zip`。
- 面向用户的安装、卸载文件使用中文名称，安装说明与它们放在同一目录。
