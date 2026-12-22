import AppKit
import CryptoKit
import Foundation

enum PluginSection: String, CaseIterable, Identifiable {
    case plugins = "插件"
    case effects = "特效"
    var id: String { rawValue }
}

struct Plugin: Codable, Identifiable, Sendable {
    let id, name, version, entry, package, runtime, install, uninstall, sha256, entrySha256: String
    let packageBytes, firstInstallBytes, estimatedInstalledBytes: Int64?
    let supersededVersions: [String]?
    let previousEntryVersions: [String: String]?
    let category: String?

    var section: PluginSection {
        category == "effects" || id == "custom-effects" ? .effects : .plugins
    }

    func isUpdate(from installed: String) -> Bool {
        if installed == version { return false }
        return supersededVersions?.contains(installed) == true ||
            installed.compare(version, options: .numeric) == .orderedAscending
    }

    func validates() -> Bool {
        id.range(of: #"^[a-z0-9-]+$"#, options: .regularExpression) != nil &&
        package.range(of: #"^[A-Za-z0-9-]+[.]zip$"#, options: .regularExpression) != nil &&
        version.range(of: #"^[0-9]+[.][0-9]+[.][0-9]+$"#, options: .regularExpression) != nil &&
        !name.isEmpty && harmless(entry) && harmless(install) && harmless(uninstall) &&
        [packageBytes, firstInstallBytes, estimatedInstalledBytes].compactMap { $0 }.allSatisfy { $0 > 0 } &&
        sha256.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil &&
        entrySha256.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }

    private func harmless(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\\")
    }
}

struct PluginIndex: Decodable {
    let schema: Int
    let plugins: [Plugin]

    init(bytes: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: bytes)
        guard schema == 1, Self.validates(plugins) else {
            throw ManagerError("仓库的插件清单格式无法验证。")
        }
    }

    static func validates(_ plugins: [Plugin]) -> Bool {
        !plugins.isEmpty && plugins.allSatisfy { $0.validates() } &&
            Set(plugins.map(\.id)).count == plugins.count
    }
}

struct ManagerRelease: Codable, Sendable {
    let schema, build: Int
    let version, sha256: String
    static let downloadURL = URL(string: "https://raw.githubusercontent.com/sudazz777/DaFenQi/refs/heads/main/dist/dafenqi-plugin-manager.dmg")!

    init(bytes: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: bytes)
        guard validates() else {
            throw ManagerError("软件版本信息无法验证。")
        }
    }

    func validates() -> Bool {
        schema == 1 && build > 0 &&
            version.range(of: #"^[0-9]+[.][0-9]+[.][0-9]+$"#, options: .regularExpression) != nil &&
            sha256.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }
}

struct VersionCatalog: Decodable {
    let schema: Int
    let manager: ManagerRelease
    let plugins: [Plugin]

    init(bytes: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: bytes)
        guard schema == 1, manager.validates(), PluginIndex.validates(plugins) else {
            throw ManagerError("统一版本清单格式无法验证。")
        }
    }
}

struct ManagerError: LocalizedError, Sendable {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

struct InstallProgress: Equatable, Sendable {
    struct Download: Equatable, Sendable {
        var label: String
        var fraction: Double? = nil
    }

    private(set) var label: String
    private(set) var fraction: Double
    private(set) var download: Download?
    private var downloadRange: ClosedRange<Double>?
    private var dependencies: Set<String> = []
    private var downloaded: Set<String> = []

    init(label: String, fraction: Double = 0) {
        self.label = label
        self.fraction = fraction
    }

    mutating func stage(_ label: String, at fraction: Double) {
        self.label = label
        self.fraction = max(self.fraction, fraction)
        download = nil
        downloadRange = nil
    }

    mutating func read(_ line: String) -> Bool {
        let previous = self
        let line = line.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("正在下载或续传 ") {
            let file = line.dropFirst("正在下载或续传 ".count).trimmingCharacters(in: CharacterSet(charactersIn: "…"))
            switch file {
            case "uv.whl":
                downloadRange = 0.10...0.15
                download = Download(label: "安装工具")
            case "final0.ckpt":
                downloadRange = 0.45...0.59
                download = Download(label: "节拍识别模型")
            case "pytorch_model.bin":
                downloadRange = 0.67...0.96
                download = Download(label: "音乐标签模型")
            default:
                downloadRange = nil
                download = Download(label: "模型配置 · \(file)")
            }
            if let start = downloadRange?.lowerBound { fraction = max(fraction, start) }
        } else if download != nil, line.first == "#",
                  let match = line.range(of: #"[0-9]{1,3}([.,][0-9]+)?\s*%$"#, options: .regularExpression),
                  let percent = Double(line[match].dropLast().trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: ",", with: ".")), (0...100).contains(percent) {
            download?.fraction = percent / 100
            if let range = downloadRange {
                fraction = max(fraction, range.lowerBound + (range.upperBound - range.lowerBound) * percent / 100)
            }
        } else if line.hasPrefix("准备独立 Python") {
            stage("准备 Python 环境", at: 0.09)
        } else if line.hasPrefix("正在安装 Python") {
            stage("安装 Python", at: 0.16)
        } else if line.hasPrefix("正在创建虚拟环境") {
            stage("配置 Python 环境", at: 0.22)
        } else if line.hasPrefix("正在安装运行依赖") {
            stage("安装运行依赖", at: 0.25)
        } else if line.hasPrefix("Downloading cpython-") {
            stage("安装 Python", at: 0.16)
            download = Download(label: "Python 运行环境")
        } else if line.hasPrefix("Installed Python ") {
            stage("配置 Python 环境", at: 0.22)
        } else if line.hasPrefix("Downloading ") || line.hasPrefix("Downloaded ") {
            if line.contains("cpython-") {
                download = nil
            } else if label == "安装运行依赖", let name = line.split(separator: " ").dropFirst().first {
                if line.hasPrefix("Downloaded ") {
                    downloaded.insert(String(name))
                } else {
                    dependencies.insert(String(name))
                }
                let total = dependencies.union(downloaded).count
                let completed = Double(downloaded.count) / Double(total)
                download = Download(label: "运行依赖 · \(downloaded.count)/\(total) 项",
                                    fraction: downloaded.isEmpty ? nil : completed)
                fraction = max(fraction, 0.25 + 0.17 * completed)
            }
        } else if label == "安装运行依赖",
                  line.hasPrefix("Prepared ") || line.hasPrefix("Installed ") || line.hasPrefix("Audited ") {
            stage("核对运行依赖", at: 0.43)
        } else if line.hasPrefix("校验本地模型") {
            stage("检查节拍模型", at: 0.45)
        } else if line.hasPrefix("正在验证运行环境") {
            stage("验证运行环境并写入脚本", at: 0.60)
        } else if line.hasPrefix("已核对脚本入口") {
            stage("已写入达芬奇脚本入口", at: 0.65)
        } else if line.hasPrefix("准备音乐标签模型") {
            stage("检查音乐标签模型", at: 0.66)
        } else if line.hasPrefix("音乐标签模型已就绪") {
            stage("完成安装核验", at: 0.98)
        } else if line.hasPrefix("音乐标签模型尚未下载完整") {
            stage("音乐标签模型待续传", at: fraction)
        } else if line.hasPrefix("正在校验下载文件") {
            download = nil
            downloadRange = nil
        }
        return self != previous
    }
}

struct Repository {
    var session = URLSession.shared

    func read(_ file: String, sha256: String? = nil) async throws -> Data {
        guard file.range(of: #"^[A-Za-z0-9-]+[.](json|zip)$"#, options: .regularExpression) != nil,
              let raw = URL(string: "https://raw.githubusercontent.com/sudazz777/DaFenQi/refs/heads/main/dist/\(file)"),
              let api = URL(string: "https://api.github.com/repos/sudazz777/DaFenQi/contents/dist/\(file)?ref=main") else {
            throw ManagerError("无效的仓库文件地址。")
        }
        do {
            let address = sha256.map { raw.appending(queryItems: [URLQueryItem(name: "sha256", value: $0)]) } ?? raw
            return try await read(address)
        } catch {
            try Task.checkCancellation()
            if (error as? URLError)?.code == .cancelled { throw error }
            return try await read(api, usingAPI: true)
        }
    }

    private func read(_ url: URL, usingAPI: Bool = false) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("DaFenQi-Plugin-Manager", forHTTPHeaderField: "User-Agent")
        if usingAPI { request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https", http.url?.host == url.host else {
            throw ManagerError("GitHub 更新地址响应异常。")
        }
        if http.statusCode == 404 {
            throw ManagerError("GitHub 稳定分支暂未提供请求的更新文件。")
        }
        if http.statusCode == 429 ||
            (http.statusCode == 403 && http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
            throw ManagerError("GitHub 暂时限制了更新查询，可以稍后再试。")
        }
        guard http.statusCode == 200 else {
            throw ManagerError("GitHub 暂时无法读取更新（HTTP \(http.statusCode)）。")
        }
        return data
    }
}

struct LocalPlugins: Sendable {
    let home: URL
    let bundle: URL

    var scripts: URL { home.appendingPathComponent("Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility") }
    var data: URL { home.appendingPathComponent("Library/Application Support/DaFenQiManager") }

    func bundledArchive(_ plugin: Plugin) -> URL {
        bundle.appendingPathComponent("dist").appendingPathComponent(plugin.package)
    }

    func archive(_ plugin: Plugin) -> URL {
        data.appendingPathComponent("packages").appendingPathComponent(plugin.id).appendingPathComponent(plugin.sha256 + ".zip")
    }

    func receipt(_ id: String) -> Plugin? {
        let file = data.appendingPathComponent("receipts").appendingPathComponent(id + ".json")
        guard let bytes = try? Data(contentsOf: file),
              let plugin = try? JSONDecoder().decode(Plugin.self, from: bytes), plugin.id == id, plugin.validates() else { return nil }
        return plugin
    }

    // Upgrades replace the original help script with a plain-text receipt.
    private func installedEntry(_ plugin: Plugin) -> URL {
        let current = scripts.appendingPathComponent(plugin.entry)
        if plugin.id == "custom-effects", !FileManager.default.fileExists(atPath: current.path),
           let versions = plugin.previousEntryVersions {
            let legacy = scripts.appendingPathComponent("自制特效.lua")
            if let data = try? Data(contentsOf: legacy), versions[digest(data)] != nil { return legacy }
        }
        return current
    }

    func installed(_ plugin: Plugin, comparing candidates: [Plugin]) -> String? {
        let file = installedEntry(plugin)
        guard let payload = try? Data(contentsOf: file) else { return nil }
        if plugin.runtime == "desktop-python" {
            let path = home.appendingPathComponent("Library/Application Support/AutoBeat/current/app/autobeat/__init__.py")
            if let text = try? String(contentsOf: path, encoding: .utf8),
               let version = text.range(of: #"[0-9]+[.][0-9]+[.][0-9]+"#, options: .regularExpression) {
                return String(text[version])
            }
            return "安装待修复"
        }
        let hash = digest(payload)
        if let saved = receipt(plugin.id), hash == saved.entrySha256 { return saved.version }
        for candidate in candidates where candidate.id == plugin.id {
            if candidate.entrySha256 == hash { return candidate.version }
            if let version = candidate.previousEntryVersions?[hash] { return version }
        }
        return "已安装，版本未知"
    }

    func installedBytes(_ plugin: Plugin) -> Int64? {
        let fm = FileManager.default
        let launcher = installedEntry(plugin)
        guard let attributes = try? fm.attributesOfItem(atPath: launcher.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        var total = size.int64Value
        var directories = [archive(plugin).deletingLastPathComponent()]
        if plugin.runtime == "desktop-python" {
            directories.append(home.appendingPathComponent("Library/Application Support/AutoBeat"))
        }
        directories = directories.filter { fm.fileExists(atPath: $0.path) }
        guard !directories.isEmpty else { return total }
        guard let output = try? command("/usr/bin/du", ["-sk"] + directories.map(\.path), directory: home) else { return nil }
        for line in output.split(separator: "\n") {
            if let blocks = line.split(separator: "\t", maxSplits: 1).first.flatMap({ Int64($0) }) {
                total += blocks * 1024
            }
        }
        return total
    }

    func run(_ plugin: Plugin, bytes: Data, removing: Bool,
             report: (@Sendable (InstallProgress) -> Void)? = nil) throws -> String {
        guard digest(bytes) == plugin.sha256 else { throw ManagerError("安装包校验失败。请重新检查更新。") }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("DaFenQi-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let zip = work.appendingPathComponent("package.zip")
        let unpacked = work.appendingPathComponent("package", isDirectory: true)
        try bytes.write(to: zip, options: .atomic)
        report?(InstallProgress(label: "解压并校验安装包", fraction: 0.05))
        _ = try command("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], directory: work)
        let scriptName = removing ? plugin.uninstall : plugin.install
        let entries = try fm.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: [.isDirectoryKey])
        let paths = [unpacked] + entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        guard let script = paths.map({ $0.appendingPathComponent(scriptName) }).first(where: { fm.fileExists(atPath: $0.path) }),
              (try? script.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true else {
            throw ManagerError("安装包中找不到插件操作脚本。")
        }
        let start = InstallProgress(label: removing ? "正在卸载插件" : "正在安装插件",
                                    fraction: plugin.runtime == "desktop-python" && !removing ? 0.08 : 0.25)
        report?(start)
        let output = try command("/bin/bash", [script.path], directory: script.deletingLastPathComponent(),
                                 progress: start, report: report)
        let launcher = scripts.appendingPathComponent(plugin.entry)
        let receipts = data.appendingPathComponent("receipts", isDirectory: true)
        let receipt = receipts.appendingPathComponent(plugin.id + ".json")
        if removing {
            guard !fm.fileExists(atPath: launcher.path) else { throw ManagerError("卸载脚本已结束，达芬奇入口仍在。\n\(output)") }
            if fm.fileExists(atPath: receipt.path) { try fm.removeItem(at: receipt) }
            let cached = archive(plugin).deletingLastPathComponent()
            if fm.fileExists(atPath: cached.path) { try fm.removeItem(at: cached) }
        } else {
            guard let installed = try? Data(contentsOf: launcher), digest(installed) == plugin.entrySha256 else {
                throw ManagerError("安装脚本已结束，但达芬奇脚本目录中的文件校验失败。\n\(output)")
            }
            let cached = archive(plugin)
            try fm.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: cached, options: .atomic)
            try fm.createDirectory(at: receipts, withIntermediateDirectories: true)
            try JSONEncoder().encode(plugin).write(to: receipt, options: .atomic)
        }
        return output
    }
}

func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func command(_ executable: String, _ args: [String], directory: URL,
             progress initialProgress: InstallProgress = InstallProgress(label: ""),
             report: (@Sendable (InstallProgress) -> Void)? = nil) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.currentDirectoryURL = directory
    let stream = Pipe()
    process.standardOutput = stream
    process.standardError = stream
    try process.run()
    let handle = stream.fileHandleForReading
    var bytes = Data()
    var pending = Data()
    var progress = initialProgress
    while true {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        bytes.append(chunk)
        if let report {
            pending.append(chunk)
            while let separator = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                let line = String(decoding: pending.prefix(upTo: separator), as: UTF8.self)
                pending.removeSubrange(pending.startIndex...separator)
                if progress.read(line) { report(progress) }
            }
        }
    }
    if let report, !pending.isEmpty, progress.read(String(decoding: pending, as: UTF8.self)) { report(progress) }
    process.waitUntilExit()
    let output = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r", with: "\n")
    guard process.terminationStatus == 0 else {
        throw ManagerError(output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "操作未完成（\(process.terminationStatus)）。" : output)
    }
    return output
}
