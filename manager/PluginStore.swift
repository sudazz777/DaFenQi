import AppKit
import CryptoKit
import Foundation

struct Plugin: Codable, Identifiable, Sendable {
    let id, name, version, entry, package, runtime, install, uninstall, sha256, entrySha256: String

    func validates() -> Bool {
        id.range(of: #"^[a-z0-9-]+$"#, options: .regularExpression) != nil &&
        package.range(of: #"^[A-Za-z0-9-]+[.]zip$"#, options: .regularExpression) != nil &&
        version.range(of: #"^[0-9]+[.][0-9]+[.][0-9]+$"#, options: .regularExpression) != nil &&
        !name.isEmpty && harmless(entry) && harmless(install) && harmless(uninstall) &&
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
        guard schema == 1, !plugins.isEmpty, plugins.allSatisfy({ $0.validates() }),
              Set(plugins.map(\.id)).count == plugins.count else {
            throw ManagerError("仓库的插件清单格式无法验证。")
        }
    }
}

struct ManagerError: LocalizedError, Sendable {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

struct InstallProgress: Equatable, Sendable {
    var label: String
    var fraction: Double? = nil

    mutating func read(_ line: String) -> Bool {
        let previous = self
        if line.hasPrefix("正在下载或续传 ") {
            label = line
            fraction = nil
        } else if label.hasPrefix("正在下载或续传 "),
                  let match = line.range(of: #"[0-9]{1,3}([.,][0-9]+)?\s*%"#, options: .regularExpression),
                  let percent = Double(line[match].dropLast().trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: ",", with: ".")), (0...100).contains(percent) {
            fraction = percent / 100
        } else if line.hasPrefix("准备独立 Python") {
            self = InstallProgress(label: "配置 Python 环境")
        } else if line.hasPrefix("校验本地模型") {
            self = InstallProgress(label: "校验节拍模型")
        } else if line.hasPrefix("准备音乐标签模型") {
            self = InstallProgress(label: "校验音乐标签模型")
        } else if line.hasPrefix("已核对脚本入口") {
            self = InstallProgress(label: "已核对达芬奇脚本入口")
        }
        return self != previous
    }
}

struct Repository {
    var session = URLSession.shared

    func read(_ file: String) async throws -> Data {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "api.github.com"
        parts.path = "/repos/sudazz777/DaFenQi/contents/dist/\(file)"
        parts.queryItems = [URLQueryItem(name: "ref", value: "main")]
        guard let url = parts.url else { throw ManagerError("无效的仓库文件地址。") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        request.setValue("DaFenQi-Plugin-Manager", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 {
            throw ManagerError("GitHub 稳定分支暂未提供插件更新清单。可使用内置安装包。")
        }
        guard status == 200 else { throw ManagerError("GitHub 暂时无法读取更新（HTTP \(status)）。") }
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

    func installed(_ plugin: Plugin, comparing candidates: [Plugin]) -> String? {
        let file = scripts.appendingPathComponent(plugin.entry)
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
        return candidates.first { $0.id == plugin.id && $0.entrySha256 == hash }?.version ?? "已安装，版本未知"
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
        report?(InstallProgress(label: "解压并校验安装包"))
        _ = try command("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], directory: work)
        let scriptName = removing ? plugin.uninstall : plugin.install
        let entries = try fm.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: [.isDirectoryKey])
        let paths = [unpacked] + entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        guard let script = paths.map({ $0.appendingPathComponent(scriptName) }).first(where: { fm.fileExists(atPath: $0.path) }),
              (try? script.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true else {
            throw ManagerError("安装包中找不到插件操作脚本。")
        }
        report?(InstallProgress(label: removing ? "正在卸载插件" : "正在安装插件"))
        let output = try command("/bin/bash", [script.path], directory: script.deletingLastPathComponent(), report: report)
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
    var progress = InstallProgress(label: "")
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
