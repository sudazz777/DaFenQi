import Foundation

@main
struct ManifestTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        var progress = InstallProgress(label: "")
        precondition(progress.read("准备独立 Python 环境…") && progress.fraction == 0.09 && progress.download == nil)
        precondition(progress.read("正在下载或续传 uv.whl…") && progress.download?.label == "安装工具")
        precondition(progress.read("###########   100.0%") && progress.download?.fraction == 1 && progress.fraction < 1)
        precondition(progress.read("正在校验下载文件 uv.whl…") && progress.download == nil)
        precondition(progress.read("正在安装运行依赖…") && progress.fraction == 0.25)
        precondition(progress.read("Downloading torch (70.2MiB)") && progress.download?.fraction == nil)
        precondition(progress.read("Downloading pyside6-addons (307.8MiB)"))
        precondition(progress.read(" Downloaded torch") && progress.download?.fraction == 0.5)
        precondition(progress.read("Prepared 55 packages in 2m") && progress.download == nil && progress.fraction == 0.43)
        precondition(progress.read("校验本地模型…") && progress.download == nil)
        precondition(progress.read("正在下载或续传 final0.ckpt…") && progress.download?.fraction == nil)
        precondition(progress.read("###########   37.5%") && progress.download?.fraction == 0.375 && progress.fraction > 0.45)
        precondition(!progress.read("###########   37.5%"))
        let beforeRetry = progress.fraction
        precondition(progress.read("正在下载或续传 final0.ckpt…") && progress.fraction == beforeRetry)
        precondition(progress.read("############  100.0%") && progress.fraction == 0.59)
        precondition(progress.read("准备音乐标签模型…") && progress.download == nil && progress.fraction == 0.66)
        precondition(progress.read("正在下载或续传 pytorch_model.bin…") && progress.download?.label == "音乐标签模型")
        precondition(progress.read("############  100.0%") && progress.download?.fraction == 1 && progress.fraction == 0.96)
        precondition(progress.read("音乐标签模型已就绪。") && progress.download == nil && progress.fraction == 0.98)
        let indexURL = root.appendingPathComponent("dist/plugin-index.json")
        let index = try PluginIndex(bytes: Data(contentsOf: indexURL))
        let catalog = try VersionCatalog(bytes: Data(contentsOf: indexURL.deletingLastPathComponent()
            .appendingPathComponent("version.json")))
        let release = try ManagerRelease(bytes: Data(contentsOf: indexURL.deletingLastPathComponent()
            .appendingPathComponent("manager-index.json")))
        precondition(catalog.manager.build == release.build && catalog.manager.sha256 == release.sha256)
        precondition(catalog.plugins.map(\.id) == index.plugins.map(\.id))
        precondition(catalog.plugins.map(\.version) == index.plugins.map(\.version))
        precondition(catalog.plugins.map(\.sha256) == index.plugins.map(\.sha256))
        let expected = ["optimized-media", "smart-beat", "srt-subtitle-style-presets",
                        "srt-to-plain-text", "subtitle-search", "custom-effects"]
        precondition(Set(index.plugins.map(\.id)) == Set(expected))
        precondition(index.plugins.filter { $0.section == .effects }.map(\.id) == ["custom-effects"])
        precondition(index.plugins.filter { $0.section == .plugins }.count == 5)
        precondition(catalog.plugins.map(\.section) == index.plugins.map(\.section))
        let smartBeat = index.plugins.first { $0.id == "smart-beat" }!
        for old in smartBeat.supersededVersions ?? [] {
            precondition(smartBeat.isUpdate(from: old))
        }
        precondition(!smartBeat.isUpdate(from: smartBeat.version))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        let local = LocalPlugins(home: work, bundle: root)
        for plugin in index.plugins {
            let bytes = try Data(contentsOf: local.bundledArchive(plugin))
            precondition(digest(bytes) == plugin.sha256)
            precondition(plugin.packageBytes == Int64(bytes.count))
            precondition(local.installed(plugin, comparing: index.plugins) == nil)
            let launcher = local.scripts.appendingPathComponent(plugin.entry)
            try FileManager.default.createDirectory(at: local.scripts, withIntermediateDirectories: true)
            try Data("a previously installed script".utf8).write(to: launcher)
            precondition(local.installed(plugin, comparing: index.plugins) != nil)
            do {
                _ = try local.run(plugin, bytes: Data("bad archive".utf8), removing: false)
                fatalError("An unverified archive was accepted")
            } catch is ManagerError {}
        }
        print("PASS all packages, detection of older installations, rejection of corrupt downloads")
    }
}
