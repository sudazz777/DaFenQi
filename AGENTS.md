# 仓库协作约定

- 用户要求后续默认直接在仓库默认分支 `main` 上更新和发布，不另建 `codex/*` 分支或 PR，除非用户另有要求。
- 安装包、文档和下载链接均使用 `main`；修改安装包内文件后，运行 `python3 tools/package_macos.py dist/DaFenQi-macOS.zip` 重新打包。
- 面向用户的安装、卸载文件使用中文名称，安装说明与它们放在同一目录。
