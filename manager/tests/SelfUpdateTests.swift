import Foundation

@main
struct SelfUpdateTests {
    static func main() throws {
        let fm = FileManager.default
        let installed = URL(fileURLWithPath: CommandLine.arguments[1])
        let archive = URL(fileURLWithPath: CommandLine.arguments[2])
        let manifest = URL(fileURLWithPath: CommandLine.arguments[3])
        let release = try ManagerRelease(bytes: Data(contentsOf: manifest))
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: fixture) }

        let target = fixture.appendingPathComponent("测试中的插件管理.app")
        try fm.copyItem(at: installed, to: target)
        let existing = try ManagerAppVersion(bundle: target)
        precondition(release.build > existing.build)
        precondition(!PreparedManagerUpdate.canReplace(installed))

        let corrupt = fixture.appendingPathComponent("corrupt.dmg")
        try Data("incomplete disk image".utf8).write(to: corrupt)
        do {
            _ = try PreparedManagerUpdate.stage(corrupt, release: release)
            fatalError("A corrupted archive was accepted")
        } catch is ManagerError {}

        let prepared = try PreparedManagerUpdate.stage(archive, release: release)
        defer { prepared.discard() }
        try ManagerAppVersion.validate(bundle: prepared.app, release: release)

        let placeholderApp = Process()
        placeholderApp.executableURL = URL(fileURLWithPath: "/bin/sleep")
        placeholderApp.arguments = ["30"]
        try placeholderApp.run()
        defer { if placeholderApp.isRunning { placeholderApp.terminate() } }
        let results = fixture.appendingPathComponent("application-support")
        let helper = try prepared.schedule(replacing: target, resultDirectory: results, relaunch: false,
                                           waitFor: placeholderApp.processIdentifier)
        Thread.sleep(forTimeInterval: 0.3)
        precondition(helper.isRunning)
        let before = try ManagerAppVersion(bundle: target)
        precondition(before.build == existing.build)
        placeholderApp.terminate()
        placeholderApp.waitUntilExit()
        helper.waitUntilExit()
        let receipt = try String(contentsOf: results.appendingPathComponent("software-update-result.txt"), encoding: .utf8)
        precondition(receipt == "管理器已自动更新至 \(release.version)。", receipt)
        try ManagerAppVersion.validate(bundle: target, release: release)
        print("PASS corrupt DMG rejected, read-only app blocked, update waits for quit, new signed app installed")
    }
}
