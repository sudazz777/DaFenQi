import Foundation

@main
struct ManifestTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        var progress = InstallProgress(label: "")
        precondition(progress.read("准备独立 Python 环境…") && progress.fraction == nil)
        precondition(progress.read("正在下载或续传 final0.ckpt…") && progress.fraction == nil)
        precondition(progress.read("###########   37.5%") && progress.fraction == 0.375)
        precondition(!progress.read("###########   37.5%"))
        precondition(progress.read("校验本地模型…") && progress.fraction == nil)
        let indexURL = root.appendingPathComponent("dist/plugin-index.json")
        let index = try PluginIndex(bytes: Data(contentsOf: indexURL))
        precondition(index.plugins.count == 5)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        let local = LocalPlugins(home: work, bundle: root)
        for plugin in index.plugins {
            let bytes = try Data(contentsOf: local.bundledArchive(plugin))
            precondition(digest(bytes) == plugin.sha256)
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
        print("PASS all five packages, detection of older installations, rejection of corrupt downloads")
    }
}
