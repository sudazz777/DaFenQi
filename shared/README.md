# 公共组件

- `python/dafenqi_shared` 包含 PySide6 主题、Python API 连接、时间线帧率、数据路径与日志配置。
- `lua/subtitle_support.lua` 包含 Lua 时间码和窗口位置读写。构建时将公共源码组合到字幕检索入口，达芬奇仍只加载一个脚本。
- `shell/downloads.sh` 负责校验、续传、按地址重试和原子落盘。模型在本机存储，独立安装包复用已验证的文件。
- `dist/plugin-index.json` 是管理器消费的有版本安装包索引。每个插件保留独立版本和库，更新记录由管理器写在用户目录。

桌面 Python 环境目前由智能踩点助手管理。`host-lua` 和 `host-python` 使用达芬奇宿主环境。`desktop-python` 可共享兼容的库，版本冲突的插件可声明独立环境。管理器由 macOS 系统框架运行，可在插件未安装时启动。
