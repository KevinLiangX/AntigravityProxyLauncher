import Foundation

/// 目标应用接入本地网关的方式，取决于它「认不认环境变量」。
///
/// 3.0.0 起默认走 `ProxyDeliveryMode.environmentOnly`：只在启动瞬间/Info.plist 里
/// 给进程一份 `HTTPS_PROXY`，不碰磁盘、不碰签名、不需要 root。只有下面三类目标
/// 仍然必须靠 dylib 注入：
///
///   - Gemini：Network.framework 内建连接，`connect()` 拦不到，需要 root SNI 分流器
///   - CLI（`agy` / `codex`）：没有 `LSEnvironment` 概念，只能由 wrapper export
///   - Antigravity **< 2.39**：那些版本的 Go 组件不读环境变量代理
///
/// 反例（不需要 dylib）：Antigravity IDE —— 它走 VS Code 的 `http.proxy` 设置。
///
/// 判据集中在这里，避免 UI 与 PatchService 各写一份版本比较而漂移。
enum ProxyDeliveryMode {
    /// 从哪个版本开始，Go 的 language_server 会按 环境变量 → scutil → 直连 解析代理。
    ///
    /// 只对 **Antigravity / Antigravity IDE（主 App 线）** 有效。另一条产品线的编号是
    /// 独立体系（IDE 当前 2.10.0），拿这张表去套会把 2.10 误判成「低于 2.39、必须修复」。
    static let environmentOnlyMinVersion = (major: 2, minor: 39)

    /// Antigravity IDE（VS Code 分支）自哪个版本起验证过 `http.proxy` 可接管模型请求。
    /// 更早的构建没有实机验证，按「需要修复」处理，留 dylib 这条退路。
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

    /// 该目标是否必须「修复」（dylib 注入）才能接上网关。
    ///
    /// 传 version 时以调用方已探测到的版本为准（UI 用 appInfo.version，避免重复读盘）；
    /// 传 nil 则自行从 targetApp 的 Info.plist 读。
    static func requiresDylibInjection(app: TargetApp, version: String? = nil) -> Bool {
        switch app.targetType {
        case .cliBinary:
            // CLI 只能靠 wrapper 里 export 环境变量。
            return true
        case .appBundle:
            switch app {
            case .gemini:
                // 原生 Network.framework，需要 root SNI 分流器。
                return true
            case .antigravityIDE:
                // IDE 是 VS Code 分支：模型请求走 Electron/Chromium 网络栈，
                // 不读 HTTPS_PROXY（实测无效），但认 VS Code 的 http.proxy 设置
                // （session.setProxy，VS Code 1.30 起就有）。因此它既不需要 dylib，
                // 也不需要环境变量，改的是 settings.json（见 IDEProxySettingsService）。
                //
                // 但「认不认」这件事只在验证过的版本上成立：给不出可信结论时保留修复入口，
                // 让用户有退路，而不是点了启动发现 IDE 静默地走直连。
                let ideVersion = version ?? installedVersion(of: FileSystemPaths.targetApp)
                guard let ideVersion,
                      let parsed = majorMinor(ideVersion) else { return true }
                let minimum = ideProxySettingsMinVersion
                return (parsed.major, parsed.minor) < (minimum.major, minimum.minor)
            case .antigravity:
                let resolved = version ?? installedVersion(of: FileSystemPaths.targetApp)
                guard let resolved else {
                    // 读不到版本时按「需要注入」处理：宁可多修一次，也不让用户点启动后静默失败。
                    return true
                }
                return !supportsEnvironmentOnly(resolved)
            case .agy, .codex:
                return true
            }
        }
    }
}
