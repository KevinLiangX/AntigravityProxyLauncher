import Foundation

/// 目标接入本地网关的方式。
///
/// 3.0.0 只有两条路：
///
///   - **App（Antigravity / IDE）**：启动瞬间注入，不落盘、不签名、不要 root。
///     Antigravity 给环境变量（Go 组件按 环境变量 → scutil → 直连 解析代理）；
///     IDE 是 VS Code 分支，写它自己的 `http.proxy`。
///   - **CLI（agy / codex）**：Go 程序只读 `ProxyFromEnvironment`，连系统代理都不看，
///     唯一能塞环境变量的时机就是它被调用的瞬间 —— 由 wrapper export。
///
/// 没有任何目标再需要 dylib 注入：Gemini 已移除，`< 2.39` 的 Antigravity 直接判为
/// 不支持（环境变量语义在那些版本里不存在，注入是唯一的退路，而那条退路不值得维护）。
enum ProxyDeliveryMode {
    /// Antigravity 自哪个版本起 Go 组件会读环境变量代理。
    /// 低于此版本：不支持，提示升级。
    static let environmentOnlyMinVersion = (major: 2, minor: 39)

    /// Antigravity IDE（VS Code 分支）自哪个版本起验证过 `http.proxy` 能接管模型请求。
    static let ideProxySettingsMinVersion = (major: 2, minor: 10)

    /// "2.40.0" → (2, 40)；无法解析时返回 nil。
    static func majorMinor(_ raw: String) -> (major: Int, minor: Int)? {
        let numbers = raw.split(separator: ".").prefix(2).compactMap { Int($0) }
        guard numbers.count == 2 else { return nil }
        return (numbers[0], numbers[1])
    }

    static func supportsEnvironmentOnly(_ version: String) -> Bool {
        guard let parsed = majorMinor(version) else { return false }
        let minimum = environmentOnlyMinVersion
        return (parsed.major, parsed.minor) >= (minimum.major, minimum.minor)
    }

    /// 读取任意 bundle 的 CFBundleShortVersionString。
    static func installedVersion(of bundle: URL) -> String? {
        let infoURL = bundle.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: infoURL) as? [String: Any] else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }

    /// 该目标的版本能不能被我们接管。
    ///
    /// 判为 false 时 UI 只能劝用户升级 —— 3.0.0 不再提供 dylib 兜底。
    static func isSupported(app: TargetApp, version: String? = nil) -> Bool {
        switch app.targetType {
        case .cliBinary:
            return true
        case .appBundle:
            let resolved = version ?? installedVersion(of: FileSystemPaths.targetApp)
            guard let resolved, let parsed = majorMinor(resolved) else {
                // 读不到版本不等于不支持：给一次启动机会，让网关日志去证明有没有流量。
                return true
            }
            switch app {
            case .antigravityIDE:
                let minimum = ideProxySettingsMinVersion
                return (parsed.major, parsed.minor) >= (minimum.major, minimum.minor)
            default:
                let minimum = environmentOnlyMinVersion
                return (parsed.major, parsed.minor) >= (minimum.major, minimum.minor)
            }
        }
    }

    /// 该目标是否需要「生成 wrapper」（唯一还存在的修复形态）。
    static func requiresProxyWrapper(app: TargetApp) -> Bool {
        app.targetType == .cliBinary
    }
}
