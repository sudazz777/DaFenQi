import Foundation

// Compile with manager/PluginStore.swift. Use an isolated HOME, never the user's real home.
@main
struct CollectionTest {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        precondition(setenv("HOME", home.path, 1) == 0)
        let local = LocalPlugins(home: home, bundle: root)
        let catalog = try VersionCatalog(bytes: Data(contentsOf: root.appendingPathComponent("dist/version.json")))
        let item = catalog.plugins.first { $0.id == "custom-effects" }!
        precondition(item.entry == "自制特效.txt")
        let help = local.scripts.appendingPathComponent("自制特效.lua")
        let bytes = try Data(contentsOf: local.bundledArchive(item))
        let base = local.scripts.deletingLastPathComponent().deletingLastPathComponent()
        let effects = base.appendingPathComponent("Templates/Edit/Effects")
        let target = effects.appendingPathComponent("SEN/文字渐变.setting")
        let old = effects.appendingPathComponent("浅杏渐白.setting")
        let other = effects.appendingPathComponent("SEN/Other.setting")
        let fuse = base.appendingPathComponent("Fuses/ApricotInk.fuse")
        let icon = effects.appendingPathComponent("SEN/文字渐变.wide@2x.png")
        try fm.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: other)
        try Data("different".utf8).write(to: target)
        do {
            _ = try local.run(item, bytes: bytes, removing: false)
            fatalError("Replaced conflicting effect")
        } catch is ManagerError {}
        precondition(!fm.fileExists(atPath: fuse.path))
        try fm.removeItem(at: target)
        let src = root.appendingPathComponent("plugins/自制特效/effects/文字渐变")
        try Data("custom".utf8).write(to: old)
        for _ in 0..<2 {
            _ = try local.run(item, bytes: bytes, removing: false)
            precondition(local.installed(item, comparing: catalog.plugins) == item.version)
            precondition(!fm.fileExists(atPath: help.path))
            let unchanged = try Data(contentsOf: old)
            precondition(unchanged == Data("custom".utf8))
            for file in [fuse, target, icon] {
                precondition(fm.contentsEqual(atPath: file.path, andPath: src.appendingPathComponent(file.lastPathComponent).path))
            }
        }
        let cached = try Data(contentsOf: local.archive(item))
        _ = try local.run(item, bytes: cached, removing: true)
        precondition(local.installed(item, comparing: catalog.plugins) == nil)
        for file in [fuse, target, icon] { precondition(!fm.fileExists(atPath: file.path)) }
        let kept = try Data(contentsOf: other)
        precondition(kept == Data("keep".utf8))
        try Data("custom".utf8).write(to: help)
        _ = try local.run(item, bytes: bytes, removing: false)
        let custom = try Data(contentsOf: help)
        precondition(custom == Data("custom".utf8))
        print("PASS conflict protection, migration, install, reinstall, receipts, cached uninstall, sibling preservation")
    }
}
