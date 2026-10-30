# DaFenQi：当前项目优化媒体清理研究

目标：macOS / DaVinci Resolve Studio，只清理当前项目涉及的优化媒体，保留渲染缓存、代理媒体和原始素材。

**当前交付是只读诊断脚本，尚未实现删除。** 本环境没有 Resolve，不能声称已在真实项目中验证。

## 为什么先诊断

Blackmagic 的 [Resolve 17 新功能指南](https://documents.blackmagicdesign.com/SupportNotes/DaVinci_Resolve_17_New_Features_Guide.pdf)说明：从 17 起，同一项目库内的项目可共享优化媒体，并需通过操作系统手动删除。这意味着优化媒体目录不能默认按项目划分；当前项目使用某份优化媒体，也不能证明其他项目不用它。

还没有验证当前版本能否通过公开 API 获取优化媒体实际路径以及跨项目引用。本工具不猜测素材 ID 与优化媒体目录 ID 的对应关系，不调用虚构的 `DeleteOptimizedMedia`，也不整删 `CacheClip` 或 `OptimizedMedia`。

## 安装和运行

无需安装 Python 或第三方库，使用 Resolve 内置的 Lua。

1. 把 `scripts/OptimizedMediaDiagnostic.lua` 放到以下用户目录（Finder 的“前往文件夹”可粘贴该路径）：

   ```text
   ~/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/
   ```

   或在终端运行 `bash install-macos.command`（在解压后的目录中运行）。
2. 重启 Resolve Studio，打开一个有优化媒体的小型测试项目。
3. 选择 **工作区 → 脚本 → Utility → OptimizedMediaDiagnostic**。
4. 桌面生成 `Resolve-OptimizedMedia-Diagnostic-日期时间.txt`。状态输出在工作区的控制台中；若 macOS 询问桌面访问权限，需允许后才能写报告。

卸载：删除上述安装目录里的 `OptimizedMediaDiagnostic.lua`。

## 诊断范围

读取实际版本号、当前项目标识、优化媒体/缓存/代理相关设置，递归检查普通媒体池文件夹中的素材标识和相关属性（最多 2000 项）。若 `GetSetting()` 返回绝对路径 `cacheDir`，对两个候选优化媒体目录列出最多三层路径，每处最多 1000 行，不跟随符号链接。文件夹深度上限 100；这不是完整的跨项目或 Power Bin 引用审计。

唯一写入是桌面的报告；不修改项目、数据库或媒体。不导出整个项目、不上传任何内容。报告可能包含项目名和本地素材路径，可脱敏后分享，但请保留 ID 之间的对应关系。报告会标明候选路径并非已验证路径。

## 实现删除前仍需核实

- 当前 Resolve 版本、优化媒体真实目录结构及素材到优化媒体的可靠对应关系。
- 同库其他项目是否引用同份优化媒体；无法证实独占时不能保证其他项目不受影响。
- 预览删除清单，准确限制到经过验证的优化媒体文件；不以扩展名或项目名称猜测归属。
- 在真实测试项目上验证保留渲染缓存、代理、源素材及其他项目所需媒体。
