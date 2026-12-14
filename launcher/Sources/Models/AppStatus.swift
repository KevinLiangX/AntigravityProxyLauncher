import Foundation

/// 目标应用的状态。
///
/// 关键区分：**「有没有修复版」只有需要注入的目标才是一个问题**。
/// 3.0.0 起 Antigravity ≥2.39 与 IDE 都是免修复直启，它们的状态不该出现
/// 「修复版」二字 —— 否则用户会以为还差一步，去找一个根本不存在的按钮。
enum AppStatus: Equatable {
    case targetAppMissing
    case targetAppUnsupportedVersion(String)
    /// 已安装、免修复，点「启动应用」即可。
    case readyToLaunch
    /// 已安装，但该版本不读环境变量代理，必须先生成修复版。
    case needsPatch
    /// 修复版存在但原版已更新。
    case patchedAppOutdated
    case patching
    case cleaning
    case patchedReady
    case launching
    /// 修复版运行中。
    case running
    /// 原件运行中（免修复直启）。
    case runningOriginal
    case repairRequired(String)
    case error(String)

    var title: String {
        let appName = FileSystemPaths.activeApp.displayName
        let isCLI = FileSystemPaths.activeApp.targetType == .cliBinary
        switch self {
        case .targetAppMissing:
            return "未检测到 \(appName)"
        case .targetAppUnsupportedVersion:
            return "版本不受支持"
        case .readyToLaunch:
            return "可以启动"
        case .needsPatch:
            return "需要修复"
        case .patchedAppOutdated:
            return "修复版已过期"
        case .patching:
            return "正在修复"
        case .cleaning:
            return "正在清理环境"
        case .patchedReady:
            return "修复完成"
        case .launching:
            return isCLI ? "正在验证" : "正在启动"
        case .running, .runningOriginal:
            return isCLI ? "\(appName) 可用" : "运行中"
        case .repairRequired:
            return "需要修复"
        case .error:
            return "错误"
        }
    }

    var description: String {
        let appName = FileSystemPaths.activeApp.displayName
        let exeName = FileSystemPaths.activeApp.executableName
        let isCLI = FileSystemPaths.activeApp.targetType == .cliBinary
        switch self {
        case .targetAppMissing:
            return "请先安装 \(appName): \(FileSystemPaths.targetApp.path)"
        case .targetAppUnsupportedVersion(let version):
            return "当前版本 \(version) 不在兼容列表中。"
        case .readyToLaunch:
            return "已安装，直接点「启动应用」即可接入网关，不需要生成修复版。"
        case .needsPatch:
            // CLI 和 App 差得远：CLI 一旦有 wrapper 就认环境变量，App 则要看版本。
            return isCLI
                ? "尚未生成代理包装（wrapper），点「修复应用」后终端里的 \(exeName) 会自动走网关。"
                : "当前版本不读环境变量代理，需要先生成修复版才能接入网关。"
        case .patchedAppOutdated:
            return "检测到原版已更新，修复版需要重新生成。"
        case .patching:
            return "正在复制、注入资源并写入元数据。"
        case .cleaning:
            return "正在移除修复版及相关配置碎片。"
        case .patchedReady:
            return isCLI ? "修复完成，可在终端使用 \(exeName) 命令。" : "修复版已就绪，可以启动。"
        case .launching:
            return isCLI ? "正在运行 \(exeName) --version 验证安装..." : "正在启动应用。"
        case .running:
            return isCLI ? "代理注入已就绪，终端执行 \(exeName) 将自动走代理。" : "修复版正在运行，模型映射已生效。"
        case .runningOriginal:
            return "正在运行，模型映射已生效。点「关闭应用」可退出。"
        case .repairRequired(let reason):
            return reason
        case .error(let message):
            return message
        }
    }
}
