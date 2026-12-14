import Foundation
import Darwin

@main
struct AntigravityProxyLauncherCLI {
    static func main() {
        do {
            try FileSystemPaths.ensureRuntimeDirectoriesExist()
        } catch {
            LauncherLogger.warn("Failed to ensure runtime directories: \(error.localizedDescription)")
        }

        // `--target agy` 让 CLI 能验证非默认目标（默认是 Antigravity）。
        // 不提供这个开关时，所有命令都打在 selectedApp 的默认值上，
        // 结果就是「agy 的 wrapper 只能靠点 GUI 才能生成」，没法脚本化验证。
        if let index = CommandLine.arguments.firstIndex(of: "--target"),
           index + 1 < CommandLine.arguments.count {
            let raw = CommandLine.arguments[index + 1]
            if let app = TargetApp.allCases.first(where: { $0.id == raw || $0.rawValue == raw }) {
                FileSystemPaths.activeApp = app
            } else {
                print("未知目标: \(raw)（可选: \(TargetApp.allCases.map(\.id).joined(separator: ", "))）")
                Darwin.exit(2)
            }
        }

        let doctor = LauncherDoctor()

        switch LauncherCLICommandParser.parse(from: CommandLine.arguments) {
        case .doctor:
            Darwin.exit(doctor.run())
        case .verifyPatched:
            Darwin.exit(doctor.verifyPatchedAppFromCLI())
        case .verifyAll:
            Darwin.exit(doctor.verifyAllTargetsFromCLI())
        case .restartGateway:
            Darwin.exit(doctor.restartGatewayFromCLI())
        case .patchAndLaunch:
            Darwin.exit(doctor.patchAndLaunchFromCLI())
        case .help:
            print(LauncherCLICommandParser.helpText)
            Darwin.exit(0)
        case .unknown(let arg):
            print("未知参数: \(arg)")
            print(LauncherCLICommandParser.helpText)
            Darwin.exit(2)
        case .none:
            print(LauncherCLICommandParser.helpText)
            Darwin.exit(0)
        }
    }
}
