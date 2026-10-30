# DaFenQi：当前项目优化媒体清理研究

目标：macOS / DaVinci Resolve Studio，只清理当前项目涉及的优化媒体，保留渲染缓存、代理媒体和原始素材。

**当前交付是只读诊断脚本，尚未实现删除。** 本环境没有 Resolve，不能声称已在真实项目中验证。

## 为什么先诊断

Blackmagic 的 [Resolve 17 新功能指南](https://documents.blackmagicdesign.com/SupportNotes/DaVinci_Resolve_17_New_Features_Guide.pdf)说明：从 17 起，同一项目库内的项目可共享优化媒体，并需通过操作系统手动删除。这意味着优化媒体目录不能默认按项目划分；当前项目使用某份优化媒体，也不能证明其他项目不用它。

还没有验证当前版本能否通过公开 API 获取优化媒体实际路径以及跨项目引用。本工具不猜测素材 ID 与优化媒体目录 ID 的对应关系，不调用虚构的 `DeleteOptimizedMedia`，也不整删 `CacheClip` 或 `OptimizedMedia`。

## 安装和运行

无需安装 Python 或第三方库，使用 Resolve 内置的 Lua。支持 Apple Silicon 和 Intel Mac。

[下载 macOS 一键安装 / 卸载包](https://github.com/sudazz777/DaFenQi/raw/refs/heads/codex/optimized-media-diagnostic/dist/DaFenQi-macOS.zip)

解压后，安装程序、卸载程序和安装说明放在同一文件夹中：

| 文件 | 用途 |
| --- | --- |
| [一键安装.command](一键安装.command) | 双击安装插件 |
| [一键卸载.command](一键卸载.command) | 双击卸载插件 |
| [安装说明.txt](安装说明.txt) | 双击查看中文安装、使用和卸载步骤 |

1. 下载并完整解压安装包，双击 **一键安装.command**。自动安装到当前用户的 Resolve 脚本目录，弹窗显示结果，无需管理员密码。请保留安装程序旁的 `scripts` 文件夹。
2. 重启 Resolve Studio，打开一个有优化媒体的小型测试项目。
3. 选择 **工作区 → 脚本 → Utility → OptimizedMediaDiagnostic**。
4. 桌面生成 `Resolve-OptimizedMedia-Diagnostic-日期时间.txt`。状态输出在工作区的控制台中；若 macOS 询问桌面访问权限，需允许后才能写报告。

安装目录：`~/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/`。

重复安装相同版本会提示无需更新；更新时先保存旧版本备份，再替换脚本，备份路径显示在结果窗口中。安装程序不自动退出或启动 Resolve。

安装程序未经 Apple 签名或公证。如 macOS 阻止打开，可在 Finder 右键文件选择“打开”；如仍被拦截，可在“系统设置 → 隐私与安全性”中按系统提示允许本次打开，无需关闭系统安全保护。

也可在终端输入 `bash `（末尾留空格），把 `一键安装.command` 拖入终端后回车。手动安装则将 `scripts/OptimizedMediaDiagnostic.lua` 复制到上述目录。

## 一键卸载

双击 **一键卸载.command**，把已安装的 `OptimizedMediaDiagnostic.lua` 移到当前用户的废纸篓，并显示结果。重启 Resolve 后脚本菜单项会消失。重复卸载会提示无需卸载。

卸载只处理本插件的脚本，保留其他脚本、旧版本备份、诊断报告和所有项目媒体。需要恢复时，按卸载弹窗中的路径从废纸篓取回脚本，放回原安装目录；也可重新运行安装程序。

## 构建安装包（开发用）

运行 `python3 tools/package_macos.py dist/DaFenQi-macOS.zip`，生成 ZIP 并为安装和卸载的 `.command` 写入可执行权限。用户安装时不需要 Python。源码中的安装和卸载程序也保留可执行权限，供 GitHub 的 Download ZIP 下载方式使用。

已在 Linux 隔离目录验证首次和重复安装、更新备份、失败保留旧文件、卸载到废纸篓、重复卸载、保护其他脚本、拒绝符号链接，以及归档可执行权限；Finder 双击、macOS 弹窗及 Resolve 菜单仍需在 Mac 实机验证。

## 诊断范围

读取实际版本号、当前项目标识、优化媒体/缓存/代理相关设置，递归检查普通媒体池文件夹中的素材标识和相关属性（最多 2000 项）。若 `GetSetting()` 返回绝对路径 `cacheDir`，对两个候选优化媒体目录列出最多三层路径，每处最多 1000 行，不跟随符号链接。文件夹深度上限 100；这不是完整的跨项目或 Power Bin 引用审计。

唯一写入是桌面的报告；不修改项目、数据库或媒体。不导出整个项目、不上传任何内容。报告可能包含项目名和本地素材路径，可脱敏后分享，但请保留 ID 之间的对应关系。报告会标明候选路径并非已验证路径。

## 实现删除前仍需核实

- 当前 Resolve 版本、优化媒体真实目录结构及素材到优化媒体的可靠对应关系。
- 同库其他项目是否引用同份优化媒体；无法证实独占时不能保证其他项目不受影响。
- 预览删除清单，准确限制到经过验证的优化媒体文件；不以扩展名或项目名称猜测归属。
- 在真实测试项目上验证保留渲染缓存、代理、源素材及其他项目所需媒体。
