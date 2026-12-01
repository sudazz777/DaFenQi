import AppKit
import SwiftUI

@MainActor
final class Manager: ObservableObject {
    @Published var bundled: [Plugin] = []
    @Published var plugins: [Plugin] = []
    @Published var installedVersions: [String: String] = [:]
    @Published var status = "正在读取插件清单…"
    @Published var log = ""
    @Published var active: String?
    @Published var progress: InstallProgress?
    @Published var checking = false
    private var activityID: UUID?
    @Published var showLog = false
    @Published var removing: Plugin?
    @Published var confirmRemoval = false

    private let local = LocalPlugins(home: FileManager.default.homeDirectoryForCurrentUser,
                                     bundle: Bundle.main.resourceURL ?? Bundle.main.bundleURL)

    init() {
        do {
            let file = local.bundle.appendingPathComponent("dist/plugin-index.json")
            bundled = try PluginIndex(bytes: Data(contentsOf: file)).plugins
            plugins = bundled
            refreshLocal()
            status = "请选择要管理的插件。"
        } catch { status = error.localizedDescription }
    }

    func refreshLocal() {
        installedVersions = Dictionary(uniqueKeysWithValues: plugins.compactMap { plugin in
            local.installed(plugin, comparing: [plugin] + bundled).map { (plugin.id, $0) }
        })
    }

    func updateAvailable(_ plugin: Plugin) -> Bool {
        guard let installed = installedVersions[plugin.id] else { return false }
        if installed == "已安装，版本未知" || installed == "安装待修复" { return true }
        return installed.compare(plugin.version, options: .numeric) == .orderedAscending
    }

    func check() async {
        guard !checking, active == nil else { return }
        checking = true
        defer { checking = false }
        do {
            let bytes = try await Repository().read("plugin-index.json")
            let remote = try PluginIndex(bytes: bytes).plugins
            let existing = Dictionary(uniqueKeysWithValues: bundled.map { ($0.id, $0) })
            plugins = remote.map { plugin in
                if let original = existing[plugin.id], original.version.compare(plugin.version, options: .numeric) == .orderedDescending {
                    return original
                }
                return plugin
            }
            refreshLocal()
            let count = plugins.filter(updateAvailable).count
            status = count == 0 ? "插件已与 GitHub 稳定版核对。" : "找到 \(count) 个可更新的插件。"
        } catch {
            refreshLocal()
            status = error.localizedDescription
        }
    }

    func perform(_ plugin: Plugin, removing: Bool) async {
        guard active == nil, !checking else { return }
        active = plugin.id
        let runID = UUID()
        activityID = runID
        progress = InstallProgress(label: removing ? "准备卸载" : "准备安装")
        log = ""
        status = removing ? "正在卸载「\(plugin.name)」…" : "正在安装「\(plugin.name)」。首次运行可能需要下载模型。"
        defer {
            activityID = nil
            progress = nil
            active = nil
            refreshLocal()
        }
        do {
            let package = removing ? local.receipt(plugin.id) ?? bundled.first(where: { $0.id == plugin.id }) ?? plugin : plugin
            let available = [local.archive(package), local.bundledArchive(package)]
            let stored = available.lazy.compactMap { try? Data(contentsOf: $0) }.first { digest($0) == package.sha256 }
            let bytes: Data
            if let stored {
                bytes = stored
            } else {
                progress = InstallProgress(label: "正在从 GitHub 获取安装包")
                bytes = try await Repository().read(package.package)
            }
            let local = local
            log = try await Task.detached(priority: .userInitiated) {
                try local.run(package, bytes: bytes, removing: removing) { event in
                    Task { @MainActor in
                        if self.activityID == runID { self.progress = event }
                    }
                }
            }.value
            if removing {
                status = "已卸载「\(plugin.name)」。重启达芬奇后菜单会更新。"
            } else if log.contains("音乐标签模型尚未下载完整") {
                status = "已安装「\(plugin.name)」。标签模型可通过「重新安装」续传。"
            } else {
                status = "已安装「\(plugin.name)」。重启达芬奇后可从「工作区 → 脚本」打开。"
            }
        } catch {
            log = error.localizedDescription
            status = "「\(plugin.name)」操作未完成。查看安装日志可了解原因。"
        }
    }
}

@main
struct PluginManagerApp: App {
    @StateObject private var manager = Manager()
    var body: some Scene {
        WindowGroup("达芬奇插件管理") {
            ManagerView(manager: manager)
                .frame(minWidth: 680, minHeight: 480)
        }
        .defaultSize(width: 760, height: 525)
    }
}

struct ManagerView: View {
    @ObservedObject var manager: Manager

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Text("达芬奇插件管理").font(.title2.bold())
                Spacer()
                Button("检查更新") { Task { await manager.check() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.checking || manager.active != nil)
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(manager.plugins) { plugin in pluginRow(plugin) }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                if let progress = manager.progress {
                    HStack {
                        Text(progress.label).lineLimit(1)
                        Spacer()
                        if let fraction = progress.fraction {
                            Text(fraction.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                        }
                    }.font(.subheadline)
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction).progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                HStack {
                    if manager.checking { ProgressView().controlSize(.small) }
                    Text(manager.status).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    if !manager.log.isEmpty { Button("安装日志") { manager.showLog = true } }
                }
            }
        }
        .padding(20)
        .sheet(isPresented: $manager.showLog) {
            VStack(alignment: .leading, spacing: 12) {
                Text("安装日志").font(.headline)
                ScrollView { Text(manager.log).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                Button("关闭") { manager.showLog = false }.keyboardShortcut(.cancelAction)
            }.padding(20).frame(width: 620, height: 400)
        }
        .alert("卸载\(manager.removing.map { "「\($0.name)」" } ?? "插件")？", isPresented: $manager.confirmRemoval) {
            Button("取消", role: .cancel) {}
            Button("卸载", role: .destructive) {
                if let removing = manager.removing { Task { await manager.perform(removing, removing: true) } }
            }
        } message: {
            if manager.removing?.id == "smart-beat" {
                Text("同时删除此插件的模型、缓存和独立环境。")
            }
        }
        .task { await manager.check() }
    }

    private func pluginRow(_ plugin: Plugin) -> some View {
        let installed = manager.installedVersions[plugin.id]
        let update = manager.updateAvailable(plugin)
        return HStack(spacing: 12) {
            Image(systemName: plugin.id == "smart-beat" ? "waveform" :
                    plugin.id == "optimized-media" ? "film" : "captions.bubble")
                .font(.title3).foregroundStyle(Color.accentColor).frame(width: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(plugin.name).font(.headline)
                Text(installed.map { update ? "已安装 \($0) · 可更新至 \(plugin.version)" : "已安装 \($0)" }
                     ?? "未安装 · \(plugin.version)")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if installed != nil {
                Button("卸载") { manager.removing = plugin; manager.confirmRemoval = true }
            }
            Button(installed == nil ? "安装" : update ? "更新" : "重新安装") {
                Task { await manager.perform(plugin, removing: false) }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(11)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        .disabled(manager.active != nil || manager.checking)
    }

}
