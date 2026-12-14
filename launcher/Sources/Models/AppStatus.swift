import Foundation

/// 目标应用的状态。
///
/// 3.0.0 只有两种目标形态，所以状态也只剩两族：
///   - **App（Antigravity / IDE）**：免修复直启，只有「能不能启动」和「版本够不够」；
///   - **CLI（agy / codex）**：`agy` 只读环境变量，需要 wrapper，于是有「有没有 wrapper」。
///
/// 不存在「修复版 App」这种东西了：dylib 注入那套整体删除（Gemini 也已移除）。
enum AppStatus: Equatable {
    case targetAppMissing
    /// 版本低于门槛，只能升级（不再提供 dylib 兜底）。
    case unsupportedVersion(String)
    /// App：已安装、点「启动应用」即可。
    case readyToLaunch
    /// CLI：还没生成 wrapper。
    case needsWrapper
    /// CLI：wrapper 记录的版本与当前二进制不一致，需要重新生成。
    case wrapperOutdated
    /// CLI：wrapper 就绪，可验证。
    case wrapperReady
    case generating
    case cleaning
    case launching
    /// 原件运行中（App 直启）或 CLI 进程运行中。
    case running
    case repairRequired(String)
    case error(String)

    var title: String {
        let appName = FileSystemPaths.activeApp.displayName
        switch self {
        case .targetAppMissing:
            return "未检测到 \(appName)"
        case .unsupportedVersion:
            return "版本过低"
        case .readyToLaunch:
            return "可以启动"
        case .needsWrapper:
            return "需要生成 wrapper"
        case .wrapperOutdated:
            return "wrapper 已过期"
        case .wrapperReady:
            return "wrapper 就绪"
        case .generating:
            return "正在生成 wrapper"
        case .cleaning:
            return "正在清理环境"
        case .launching:
            return FileSystemPaths.activeApp.targetType == .cliBinary ? "正在验证" : "正在启动"
        case .running:
            return FileSystemPaths.activeApp.targetType == .cliBinary ? "\(appName) 可用" : "运行中"
        case .repairRequired:
            return "需要重新生成"
        case .error:
            return "错误"
        }
    }

    var description: String {
        let appName = FileSystemPaths.activeApp.displayName
        let exeName = FileSystemPaths.activeApp.executableName
        switch self {
        case .targetAppMissing:
            return "请先安装 \(appName): \(FileSystemPaths.targetApp.path)"
        case .unsupportedVersion(let version):
            return "当前版本 \(version) 不支持：3.0.0 要求 Antigravity ≥ 2.39、IDE ≥ 2.10。请升级后重试，不再提供注入兜底。"
        case .readyToLaunch:
            return "已安装，直接点「启动应用」即可接入网关，不修改任何文件。"
        case .needsWrapper:
            return "尚未生成代理包装（wrapper），点「生成 wrapper」后终端里的 \(exeName) 会自动走网关。"
        case .wrapperOutdated:
            return "检测到 CLI 已更新，wrapper 需要重新生成。"
        case .wrapperReady:
            return "wrapper 就绪，可在终端使用 \(exeName) 命令。"
        case .generating:
            return "正在复制真二进制并生成代理 wrapper。"
        case .cleaning:
            return "正在移除 wrapper 及相关配置碎片。"
        case .launching:
            return "正在运行 \(exeName) --version 验证安装..."
        case .running:
            return "模型映射已生效。"
        case .repairRequired(let reason):
            return reason
        case .error(let message):
            return message
        }
    }
}
