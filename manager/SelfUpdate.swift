import AppKit
import Darwin
import Foundation

struct ManagerAppVersion {
    static let bundleIdentifier = "cn.dafenqi.plugin-manager"
    static let bundleName = "达芬奇插件管理.app"
    let version: String
    let build: Int

    init(bundle: URL) throws {
        let info = bundle.appendingPathComponent("Contents/Info.plist")
        let bytes = try Data(contentsOf: info)
        guard let values = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              values["CFBundleIdentifier"] as? String == Self.bundleIdentifier,
              values["CFBundleExecutable"] as? String == "dafenqi-manager",
              let version = values["CFBundleShortVersionString"] as? String,
              let buildValue = values["CFBundleVersion"] as? String,
              let build = Int(buildValue), build > 0 else {
            throw ManagerError("无法确认管理器应用的标识或版本。")
        }
        if let minimum = values["LSMinimumSystemVersion"] as? String {
            let parts = minimum.split(separator: ".").compactMap { Int($0) }
            guard let major = parts.first,
                  ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
                    majorVersion: major, minorVersion: parts.dropFirst().first ?? 0,
                    patchVersion: parts.dropFirst(2).first ?? 0)) else {
                throw ManagerError("新版管理器需要更新的 macOS。")
            }
        }
        self.version = version
        self.build = build
    }

    static func validate(bundle: URL, release: ManagerRelease) throws {
        let version = try Self(bundle: bundle)
        guard version.version == release.version, version.build == release.build else {
            throw ManagerError("更新包中的软件版本与 GitHub 不一致。")
        }
        _ = try command("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path],
                        directory: bundle.deletingLastPathComponent())
    }
}

struct PreparedManagerUpdate: Sendable {
    let work: URL
    let release: ManagerRelease
    var app: URL { work.appendingPathComponent(ManagerAppVersion.bundleName) }

    static func canReplace(_ app: URL) -> Bool {
        let parent = app.deletingLastPathComponent()
        return app.pathExtension == "app" &&
            FileManager.default.isWritableFile(atPath: parent.path) &&
            (try? parent.resourceValues(forKeys: [.volumeIsReadOnlyKey])).flatMap(\.volumeIsReadOnly) == false
    }

    static func download(_ release: ManagerRelease) async throws -> Self {
        let archive = ManagerRelease.downloadURL.appending(queryItems: [URLQueryItem(name: "sha256", value: release.sha256)])
        let request = URLRequest(url: archive, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        let (file, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", ["github.com", "raw.githubusercontent.com"].contains(http.url?.host ?? "") else {
            throw ManagerError("无法从 GitHub 下载软件更新。")
        }
        return try await Task.detached(priority: .utility) {
            try stage(file, release: release)
        }.value
    }

    static func stage(_ diskImage: URL, release: ManagerRelease) throws -> Self {
        let size = try diskImage.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 100 * 1024 * 1024,
              digest(try Data(contentsOf: diskImage, options: .mappedIfSafe)) == release.sha256 else {
            throw ManagerError("软件更新安装包校验失败，请重新检查更新。")
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("DaFenQiManagerUpdate-" + UUID().uuidString, isDirectory: true)
        let mount = work.appendingPathComponent("mounted", isDirectory: true)
        let update = Self(work: work, release: release)
        var mounted = false
        var staged = false
        defer {
            if mounted {
                mounted = (try? command("/usr/bin/hdiutil", ["detach", mount.path], directory: work)) == nil
            }
            if !staged && !mounted { update.discard() }
        }
        try fm.createDirectory(at: work, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        _ = try command("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen",
                        "-mountpoint", mount.path, diskImage.path], directory: work)
        mounted = true
        let source = mount.appendingPathComponent(ManagerAppVersion.bundleName)
        guard try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw ManagerError("软件更新安装包的应用路径无法验证。")
        }
        try ManagerAppVersion.validate(bundle: source, release: release)
        try fm.copyItem(at: source, to: update.app)
        _ = try command("/usr/bin/hdiutil", ["detach", mount.path], directory: work)
        mounted = false
        staged = true
        return update
    }

    func discard() { try? FileManager.default.removeItem(at: work) }

    func schedule(replacing installed: URL, resultDirectory: URL, relaunch: Bool,
                  waitFor pid: Int32 = ProcessInfo.processInfo.processIdentifier) throws -> Process {
        let target = installed.resolvingSymlinksInPath()
        guard Self.canReplace(target) else { throw ManagerError("当前位置无法更新，请将管理器拖到「应用程序」。") }
        let installedBuild = try ManagerAppVersion(bundle: target).build
        guard release.build > installedBuild else { throw ManagerError("此软件版本已经安装。") }
        let fm = FileManager.default
        try fm.createDirectory(at: resultDirectory, withIntermediateDirectories: true)
        let helper = work.appendingPathComponent("install-manager-update")
        if !fm.fileExists(atPath: helper.path) {
            let original = target.appendingPathComponent("Contents/Helpers/install-manager-update")
            try fm.copyItem(at: original, to: helper)
        }
        let plan = ManagerUpdatePlan(target: target, resultDirectory: resultDirectory, pid: pid,
                                     previousBuild: installedBuild, release: release, relaunch: relaunch)
        let file = work.appendingPathComponent("plan.json")
        try JSONEncoder().encode(plan).write(to: file, options: .atomic)
        let process = Process()
        process.executableURL = helper
        process.arguments = [file.path]
        process.currentDirectoryURL = work
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
}

struct ManagerUpdatePlan: Codable {
    let target: URL
    let resultDirectory: URL
    let pid: Int32
    let previousBuild: Int
    let release: ManagerRelease
    let relaunch: Bool
    var result: URL { resultDirectory.appendingPathComponent("software-update-result.txt") }

    func install(from work: URL) throws {
        let deadline = Date().addingTimeInterval(45)
        while kill(pid, 0) == 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        let targetPath = target.resolvingSymlinksInPath().path
        guard kill(pid, 0) != 0, errno == ESRCH,
              !NSRunningApplication.runningApplications(withBundleIdentifier: ManagerAppVersion.bundleIdentifier)
                .contains(where: { $0.bundleURL?.resolvingSymlinksInPath().path == targetPath }) else {
            throw ManagerError("管理器仍在运行，本次更新未安装。")
        }
        let lockFile = resultDirectory.appendingPathComponent("software-update.lock")
        let lock = Darwin.open(lockFile.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw ManagerError("无法锁定软件更新。") }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ManagerError("另一个软件更新正在安装。") }
        guard PreparedManagerUpdate.canReplace(target),
              try ManagerAppVersion(bundle: target).build == previousBuild,
              release.build > previousBuild else {
            throw ManagerError("当前安装位置或版本已变化，请重新检查软件更新。")
        }
        let source = work.appendingPathComponent(ManagerAppVersion.bundleName)
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        let sibling = parent.appendingPathComponent(".DaFenQiUpdate-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: sibling) }
        let replacement = sibling.appendingPathComponent(ManagerAppVersion.bundleName)
        try fm.copyItem(at: source, to: replacement)
        try ManagerAppVersion.validate(bundle: replacement, release: release)
        // Both bundles are on the same volume. Swap them atomically only after validation.
        guard renameatx_np(AT_FDCWD, replacement.path, AT_FDCWD, target.path, UInt32(RENAME_SWAP)) == 0 else {
            throw ManagerError("无法替换管理器应用，请下载 DMG 手动安装。")
        }
    }
}
