import Foundation

@main
struct SelfUpdateInstaller {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { return }
        let file = URL(fileURLWithPath: CommandLine.arguments[1])
        let work = file.deletingLastPathComponent()
        guard file.lastPathComponent == "plan.json",
              work.lastPathComponent.hasPrefix("DaFenQiManagerUpdate-") else { return }
        let plan = try JSONDecoder().decode(ManagerUpdatePlan.self, from: Data(contentsOf: file))
        guard plan.pid > 1 else { return }
        defer { try? FileManager.default.removeItem(at: work) }
        let message: String
        do {
            try plan.install(from: work)
            message = "管理器已自动更新至 \(plan.release.version)。"
        } catch {
            message = "管理器更新未完成。\(error.localizedDescription)"
        }
        try? message.write(to: plan.result, atomically: true, encoding: .utf8)
        if plan.relaunch {
            _ = try? command("/usr/bin/open", ["-n", "-a", plan.target.path],
                             directory: plan.target.deletingLastPathComponent())
        }
    }
}
