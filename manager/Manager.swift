import AppKit
import SwiftUI

@MainActor
final class Manager: ObservableObject {
    @Published var bundled: [Plugin] = []
    @Published var plugins: [Plugin] = []
    @Published var githubVersions: [String: String] = [:]
    @Published var installedVersions: [String: String] = [:]
    @Published var installedSizes: [String: Int64] = [:]
    @Published var status = "正在读取插件清单…"
    @Published var log = ""
    @Published var active: String?
    @Published var progress: InstallProgress?
    @Published var checking = false
    @Published var checkingSoftware = false
    @Published var softwareUpdate: ManagerRelease?
    @Published var showSoftwareUpdate = false
    private var activityID: UUID?
    private var sizeTask: Task<Void, Never>?
    @Published var showLog = false
    @Published var removing: Plugin?
    @Published var confirmRemoval = false

    private let local = LocalPlugins(home: FileManager.default.homeDirectoryForCurrentUser,
                                     bundle: Bundle.main.resourceURL ?? Bundle.main.bundleURL)
    let softwareVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
    private let softwareBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0

    var busy: Bool { checking || checkingSoftware || active != nil }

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
        let installed = plugins.filter { installedVersions[$0.id] != nil }
        installedSizes = installedSizes.filter { installedVersions[$0.key] != nil }
        sizeTask?.cancel()
        let local = local
        sizeTask = Task {
            let measured = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: installed.compactMap { plugin in
                    local.installedBytes(plugin).map { (plugin.id, $0) }
                })
            }.value
            if !Task.isCancelled { installedSizes = measured }
        }
    }

    func updateAvailable(_ plugin: Plugin) -> Bool {
        guard let installed = installedVersions[plugin.id] else { return false }
        if installed == "已安装，版本未知" || installed == "安装待修复" { return true }
        return plugin.isUpdate(from: installed)
    }

    func check() async {
        guard !busy else { return }
        checking = true
        defer { checking = false }
        do {
            let bytes = try await Repository().read("plugin-index.json")
            let remote = try PluginIndex(bytes: bytes).plugins
            githubVersions = Dictionary(uniqueKeysWithValues: remote.map { ($0.id, $0.version) })
            plugins = remote
            refreshLocal()
            let count = plugins.filter(updateAvailable).count
            status = count == 0 ? "已读取 GitHub 稳定版版本。" : "发现 \(count) 个 GitHub 插件更新。"
        } catch {
            githubVersions = [:]
            refreshLocal()
            status = error.localizedDescription
        }
    }

    func checkSoftware() async {
        guard !busy else { return }
        checkingSoftware = true
        defer { checkingSoftware = false }
        do {
            let release = try ManagerRelease(bytes: await Repository().read("manager-index.json"))
            if release.build > softwareBuild {
                softwareUpdate = release
                showSoftwareUpdate = true
                status = "达芬奇插件管理 \(release.version) 可下载。"
            } else {
                status = "当前软件版本 \(softwareVersion) · GitHub 稳定版 \(release.version)。"
            }
        } catch {
            status = "检查软件更新失败。\(error.localizedDescription)"
        }
    }

    func perform(_ plugin: Plugin, removing: Bool) async {
        guard !busy else { return }
        active = plugin.id
        let runID = UUID()
        activityID = runID
        progress = InstallProgress(label: removing ? "准备卸载" : "准备安装")
        log = ""
        status = removing ? "正在卸载「\(plugin.name)」…" : "正在安装「\(plugin.name)」。首次运行可能需要下载模型。"
        defer {
            activityID = nil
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
                progress = InstallProgress(label: "获取插件安装包", fraction: 0.02)
                bytes = try await Repository().read(package.package)
            }
            let local = local
            log = try await Task.detached(priority: .userInitiated) {
                try local.run(package, bytes: bytes, removing: removing) { event in
                    Task { @MainActor in
                        if self.activityID == runID, event.fraction >= (self.progress?.fraction ?? 0) {
                            self.progress = event
                        }
                    }
                }
            }.value
            if removing {
                progress = nil
                status = "已卸载「\(plugin.name)」。重启达芬奇后菜单会更新。"
            } else if log.contains("音乐标签模型尚未下载完整") {
                progress = InstallProgress(label: "音乐标签模型待续传", fraction: progress?.fraction ?? 0.66)
                status = "已安装「\(plugin.name)」。标签模型可通过「重新安装」续传。"
            } else {
                progress = InstallProgress(label: "安装完成", fraction: 1)
                status = "已安装「\(plugin.name)」。重启达芬奇后可从「工作区 → 脚本」打开。"
            }
        } catch {
            progress = nil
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
                VStack(alignment: .leading, spacing: 3) {
                    Text("达芬奇插件管理").font(.title2.bold())
                    Text("软件版本 \(manager.softwareVersion)").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button("检查软件更新") { Task { await manager.checkSoftware() } }
                    .disabled(manager.busy)
                Button("检查插件更新") { Task { await manager.check() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.busy)
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(manager.plugins) { plugin in pluginRow(plugin) }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                if let progress = manager.progress {
                    progressBar("整体进度 · \(progress.label)", fraction: progress.fraction)
                    if let download = progress.download {
                        progressBar("当前下载 · \(download.label)", fraction: download.fraction)
                    }
                }
                HStack {
                    if manager.checking || manager.checkingSoftware { ProgressView().controlSize(.small) }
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
        .alert("发现软件新版本", isPresented: $manager.showSoftwareUpdate, presenting: manager.softwareUpdate) { _ in
            Button("下载新版 DMG") { NSWorkspace.shared.open(ManagerRelease.downloadURL) }
            Button("稍后", role: .cancel) {}
        } message: { release in
            Text("当前版本 \(manager.softwareVersion)，GitHub 稳定版 \(release.version)。")
        }
        .task { await manager.check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await manager.check() }
        }
    }

    private func progressBar(_ label: String, fraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label).lineLimit(1)
                Spacer()
                if let fraction {
                    Text("\(Int(fraction * 100))%").monospacedDigit()
                }
            }.font(.subheadline)
            if let fraction {
                ProgressView(value: fraction).progressViewStyle(.linear).accessibilityLabel(label)
            } else {
                ProgressView().progressViewStyle(.linear).accessibilityLabel(label)
            }
        }
    }

    private func pluginDetails(_ plugin: Plugin, installed: String?, update: Bool) -> String {
        var details = [installed.map { "已安装 \($0)" } ?? "未安装"]
        if let version = manager.githubVersions[plugin.id] {
            details.append("GitHub \(version)")
        } else if installed == nil || update {
            details.append("可安装 \(plugin.version)")
        }
        if let bytes = manager.installedSizes[plugin.id] {
            details.append("本机占用 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
        } else if installed == nil, let estimate = plugin.estimatedInstalledBytes {
            details.append("预计占用约 \(ByteCountFormatter.string(fromByteCount: estimate, countStyle: .file))")
        }
        if let total = plugin.firstInstallBytes {
            details.append("首次下载约 \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
        } else if installed == nil {
            let bytes = plugin.packageBytes ?? manager.bundled.first { $0.sha256 == plugin.sha256 }?.packageBytes
            if let bytes { details.append("安装包 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))") }
        }
        return details.joined(separator: " · ")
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
                Text(pluginDetails(plugin, installed: installed, update: update))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .help(plugin.runtime == "desktop-python" ? "本机占用包含插件、运行环境、模型和安装缓存。首次下载量为估算。" : "")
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
        .disabled(manager.busy)
    }

}
