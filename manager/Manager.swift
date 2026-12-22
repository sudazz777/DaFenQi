import AppKit
import SwiftUI

@MainActor
final class Manager: ObservableObject {
    enum CheckScope { case automatic, plugins, software }

    @Published var section: PluginSection = .plugins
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
    @Published private(set) var readingCatalog = false
    @Published var softwareStatus: String?
    @Published private(set) var preparedUpdate: PreparedManagerUpdate?
    @Published private(set) var softwareDownloadAvailable = false
    private var relaunchForUpdate = false
    private var activityID: UUID?
    private var sizeTask: Task<Void, Never>?
    @Published var showLog = false
    @Published var removing: Plugin?
    @Published var confirmRemoval = false

    private let local = LocalPlugins(home: FileManager.default.homeDirectoryForCurrentUser,
                                     bundle: Bundle.main.resourceURL ?? Bundle.main.bundleURL)
    let softwareVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
    private let softwareBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0

    var busy: Bool { active != nil }

    init() {
        do {
            let file = local.bundle.appendingPathComponent("dist/plugin-index.json")
            bundled = try PluginIndex(bytes: Data(contentsOf: file)).plugins
            plugins = bundled
            refreshLocal()
            status = "请选择要管理的插件。"
        } catch { status = error.localizedDescription }
        let result = local.data.appendingPathComponent("software-update-result.txt")
        if let message = try? String(contentsOf: result, encoding: .utf8) {
            softwareStatus = message
            try? FileManager.default.removeItem(at: result)
        }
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

    func monitorUpdates() async {
        while !Task.isCancelled {
            await checkUpdates(.automatic)
            do { try await Task.sleep(for: .seconds(24 * 60 * 60)) }
            catch { return }
        }
    }

    func checkUpdates(_ scope: CheckScope) async {
        let checkPlugins = scope != .software
        let checkSoftware = scope != .plugins && !checkingSoftware && preparedUpdate == nil
        guard !readingCatalog, checkPlugins || checkSoftware else { return }
        readingCatalog = true
        checking = checkPlugins
        if checkSoftware { checkingSoftware = true }
        defer { if checkSoftware { checkingSoftware = false } }
        if scope == .software { softwareStatus = "正在检查软件更新…" }

        let catalog: VersionCatalog
        do {
            catalog = try VersionCatalog(bytes: await Repository().read("version.json"))
        } catch {
            readingCatalog = false
            checking = false
            guard !Task.isCancelled else { return }
            if checkPlugins {
                githubVersions = [:]
                if !busy { status = "暂时无法检查更新。已安装的插件仍可使用。" }
            }
            if scope == .software { softwareStatus = "检查软件更新失败。\(error.localizedDescription)" }
            return
        }
        readingCatalog = false
        checking = false
        if checkPlugins {
            githubVersions = Dictionary(uniqueKeysWithValues: catalog.plugins.map { ($0.id, $0.version) })
            // A cached public index can predate the app bundle. Never offer a downgrade.
            plugins = catalog.plugins.map { remote in
                if let local = bundled.first(where: { $0.id == remote.id }),
                   local.isUpdate(from: remote.version), !remote.isUpdate(from: local.version) {
                    return local
                }
                return remote
            } + bundled.filter { local in !catalog.plugins.contains { $0.id == local.id } }
            if !busy {
                refreshLocal()
                let count = plugins.filter(updateAvailable).count
                status = count == 0 ? "已读取 GitHub 稳定版版本。" : "发现 \(count) 个 GitHub 插件更新。"
            }
        }
        if checkSoftware { await prepareSoftwareUpdate(catalog.manager, automatic: scope == .automatic) }
    }

    private func prepareSoftwareUpdate(_ release: ManagerRelease, automatic: Bool) async {
        guard release.build > softwareBuild else {
            softwareDownloadAvailable = false
            if !automatic {
                softwareStatus = "当前软件版本 \(softwareVersion) · GitHub 稳定版 \(release.version)。"
            }
            return
        }
        softwareDownloadAvailable = true
        guard PreparedManagerUpdate.canReplace(Bundle.main.bundleURL) else {
            softwareStatus = "新版 \(release.version) 可用。将管理器拖到「应用程序」后即可自动安装。"
            return
        }
        softwareStatus = "正在后台下载管理器 \(release.version)…"
        do {
            let prepared = try await PreparedManagerUpdate.download(release)
            if Task.isCancelled {
                prepared.discard()
                return
            }
            preparedUpdate = prepared
            softwareDownloadAvailable = false
            softwareStatus = "管理器 \(release.version) 已就绪，退出时自动安装。"
        } catch {
            if Task.isCancelled { return }
            softwareStatus = "管理器 \(release.version) 暂未能自动准备。可重试或下载 DMG。"
            NSLog("Manager software update preparation failed: %@", error.localizedDescription)
        }
    }

    func requestUpdateRestart() {
        guard preparedUpdate != nil, !busy else { return }
        relaunchForUpdate = true
        NSApp.terminate(nil)
    }

    func scheduleUpdateAtQuit() -> Bool {
        guard let update = preparedUpdate else { return true }
        if active != nil {
            update.discard()
            return true
        }
        do {
            _ = try update.schedule(replacing: Bundle.main.bundleURL, resultDirectory: local.data,
                                    relaunch: relaunchForUpdate)
            return true
        } catch {
            let message = "管理器更新未能启动。\(error.localizedDescription)"
            if relaunchForUpdate {
                relaunchForUpdate = false
                softwareStatus = message
                return false
            }
            try? message.write(to: local.data.appendingPathComponent("software-update-result.txt"),
                               atomically: true, encoding: .utf8)
            update.discard()
            return true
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
            progress = nil
            active = nil
            refreshLocal()
        }
        do {
            if removing && plugin.id == "custom-effects" && local.receipt(plugin.id) == nil &&
                !FileManager.default.fileExists(atPath: local.scripts.appendingPathComponent(plugin.entry).path) {
                throw ManagerError("请先更新旧版自制特效，再卸载。")
            }
            let package = removing ? local.receipt(plugin.id) ?? bundled.first(where: { $0.id == plugin.id }) ?? plugin : plugin
            let available = [local.archive(package), local.bundledArchive(package)]
            let stored = available.lazy.compactMap { try? Data(contentsOf: $0) }.first { digest($0) == package.sha256 }
            let bytes: Data
            if let stored {
                bytes = stored
            } else {
                progress = InstallProgress(label: "获取插件安装包", fraction: 0.02)
                bytes = try await Repository().read(package.package, sha256: package.sha256)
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
                status = "已卸载「\(plugin.name)」。重启达芬奇后菜单会更新。"
            } else if plugin.id == "custom-effects" {
                status = "已安装「自制特效」。重启达芬奇后，请打开「工具箱 → 特效 → SEN」。"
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

@MainActor
final class ManagerLifecycle: NSObject, NSApplicationDelegate {
    let manager = Manager()
    private var updateMonitor: Task<Void, Never>?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard updateMonitor == nil else { return }
        updateMonitor = Task { await manager.monitorUpdates() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard manager.scheduleUpdateAtQuit() else { return .terminateCancel }
        updateMonitor?.cancel()
        return .terminateNow
    }
}

@main
struct PluginManagerApp: App {
    @NSApplicationDelegateAdaptor(ManagerLifecycle.self) private var lifecycle
    var body: some Scene {
        WindowGroup("达芬奇插件管理") {
            ManagerView(manager: lifecycle.manager)
                .frame(minWidth: 680, minHeight: 480)
        }
        .defaultSize(width: 760, height: 578)
    }
}

struct ManagerView: View {
    @ObservedObject var manager: Manager

    private func tabTitle(_ section: PluginSection) -> String {
        let items = manager.plugins.filter { $0.section == section }
        let updates = items.filter(manager.updateAvailable).count
        let count = "\(section.rawValue)  \(items.count)"
        return updates > 0 ? count + " · \(updates) 可更新" : count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("达芬奇插件管理").font(.title2.bold())
                    Text("软件版本 \(manager.softwareVersion)").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button("检查软件更新") { Task { await manager.checkUpdates(.software) } }
                    .disabled(manager.readingCatalog || manager.checkingSoftware || manager.preparedUpdate != nil)
                Button("检查插件更新") { Task { await manager.checkUpdates(.plugins) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(manager.readingCatalog)
            }
            Picker("分类", selection: $manager.section) {
                ForEach(PluginSection.allCases) { group in
                    Text(tabTitle(group)).tag(group)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.large)
            .accessibilityLabel("插件和特效分类")
            ScrollView {
                let items = manager.plugins.filter { $0.section == manager.section }
                VStack(spacing: 8) {
                    if items.isEmpty {
                        Text("此分类暂无内容，请点击「检查插件更新」。")
                            .foregroundStyle(.secondary).padding(.vertical, 36)
                    }
                    ForEach(items) { plugin in pluginRow(plugin) }
                }
                .padding(.trailing, 4)
            }
            VStack(alignment: .leading, spacing: 7) {
                if let progress = manager.progress {
                    progressBar("整体进度 · \(progress.label)", fraction: progress.fraction)
                    if let download = progress.download {
                        progressBar("当前下载 · \(download.label)", fraction: download.fraction)
                    }
                }
                HStack {
                    if manager.checking { ProgressView().controlSize(.small) }
                    Text(manager.status).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer()
                    if !manager.log.isEmpty { Button("安装日志") { manager.showLog = true } }
                }
                if let status = manager.softwareStatus {
                    HStack {
                        if manager.checkingSoftware { ProgressView().controlSize(.small) }
                        Text(status).foregroundStyle(.secondary).lineLimit(2)
                        Spacer()
                        if manager.preparedUpdate != nil {
                            Button("更新并重启") { manager.requestUpdateRestart() }
                                .disabled(manager.busy)
                        } else if manager.softwareDownloadAvailable {
                            Button("下载 DMG") { NSWorkspace.shared.open(ManagerRelease.downloadURL) }
                        }
                    }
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
            if manager.removing?.section == .effects {
                Text("卸载后，引用这些特效的工程可能无法正常显示。请先确认工程不再依赖这些特效。")
            } else if manager.removing?.id == "smart-beat" {
                Text("同时删除此插件的模型、缓存和独立环境。")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !manager.busy { manager.refreshLocal() }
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
            Image(systemName: plugin.section == .effects ? "wand.and.stars" :
                    plugin.id == "smart-beat" ? "waveform" :
                    plugin.id == "optimized-media" ? "film" : "captions.bubble")
                .font(.title3).foregroundStyle(Color.accentColor).frame(width: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(plugin.name).font(.headline)
                if plugin.id == "custom-effects" {
                    Text("文字渐变  ·  工具箱 → 特效 → SEN").font(.subheadline)
                }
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
