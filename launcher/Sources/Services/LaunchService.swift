import Foundation
import AppKit
import Darwin
import OSLog

private let log = Logger(subsystem: "com.antigravity.proxylauncher", category: "Launch")

enum LaunchError: LocalizedError {
    case cliSmokeTestFailed(String)
    case appBundleLaunchFailed(String)

    var errorDescription: String? {
        switch self {
        case .cliSmokeTestFailed(let output):
            return "CLI 验证失败: \(output)"
        case .appBundleLaunchFailed(let reason):
            return reason
        }
    }
}

final class LaunchService {
    private var activeAppPID: pid_t?
    var onAppTerminated: (() -> Void)?


    init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stopManagedPatchedApp()
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let pid = self.activeAppPID,
                  let terminatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  terminatedApp.processIdentifier == pid else { return }
            self.activeAppPID = nil
            self.onAppTerminated?()
        }

        // P1: proactively ensure a valid combined CA bundle at Launcher startup (silent), so the
        // target app gets a correct bundle on first launch instead of hitting a stale/partial one.
        Task.detached(priority: .utility) { [weak self] in
            _ = self?.ensureCombinedCABundle()
        }
    }

    /// 本地网关端口与「绝不进网关」的旁路网段。
    /// aTrust / Tailscale 的内网段必须在这里：否则环境变量代理会把内网流量也卷进网关，
    /// 表现是 VPN 断连、`2.0.0.1` 之类的地址不可达。
    static let gatewayPort = "18081"
    static let gatewayBypassList = [
        "127.0.0.1", "localhost", "::1",
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
        "100.64.0.0/10", "2.0.0.1/32", "*.local"
    ].joined(separator: ",")

    func launchPatchedApp(settings: AppSettings? = nil) async throws -> String? {
        // CLI targets: run a smoke test, return version output
        if FileSystemPaths.activeApp.targetType == .cliBinary {
            return try await launchCLISmokeTest(settings: settings)
        }

        // 停止已有实例必须在后台线程，避免阻塞主线程（内部有轮询等待）
        stopManagedPatchedApp()

        // Pre-launch diagnostics: check critical files exist
        let patchedAppURL = FileSystemPaths.patchedApp
        guard FileManager.default.fileExists(atPath: patchedAppURL.path) else {
            throw LaunchError.appBundleLaunchFailed("修复版 App 不存在: \(patchedAppURL.path)，请先执行修复")
        }

        let resourcesDir = patchedAppURL.appendingPathComponent("Contents/Resources")
        let dylibPath = resourcesDir.appendingPathComponent("libAntigravityTun.dylib").path
        guard FileManager.default.fileExists(atPath: dylibPath) else {
            throw LaunchError.appBundleLaunchFailed("dylib 缺失: \(dylibPath)，请重新修复")
        }

        let executablePath = patchedAppURL
            .appendingPathComponent("Contents/MacOS/\(FileSystemPaths.activeApp.executableName)").path
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw LaunchError.appBundleLaunchFailed("可执行文件不可用: \(executablePath)，请重新修复")
        }

        try? clearQuarantineAttributes()

        // 启动前对齐 FakeIP 策略：历史版本把「是否需要 FakeIP」放在全局开关上，
        // 导致多应用共存时互相踩。现在改成按进程排除，这里保证配置与当前目标一致，
        // 用户直接点「启动」（不走修复）也不会拿到过期的配置。
        try? FakeIPBypassService.applyForTunnelApps()

        prepareIDEProxySettings()

        let config = NSWorkspace.OpenConfiguration()
        let activeApp = FileSystemPaths.activeApp
        config.arguments = activeApp.launchArguments

        var env = ProcessInfo.processInfo.environment
        // 移除代理环境变量，避免 Go 程序（language_server）
        // 错误地将系统代理当作 HTTP CONNECT 代理使用
        env.removeValue(forKey: "HTTP_PROXY")
        env.removeValue(forKey: "HTTPS_PROXY")
        env.removeValue(forKey: "http_proxy")
        env.removeValue(forKey: "https_proxy")
        env.removeValue(forKey: "ALL_PROXY")
        env.removeValue(forKey: "all_proxy")

        for (key, value) in activeApp.environmentVariables {
            env[key] = value
        }

        env["DYLD_INSERT_LIBRARIES"] = dylibPath
        env["ANTIGRAVITY_CONFIG"] = FileSystemPaths.userProxyConfigFile.path
        // Dylib 日志：始终开启文件写入，级别由代理配置控制
        env["ANTIGRAVITY_LOG_FILE"] = "1"
        let proxyCfg = (try? ProxyConfigService().loadForEditor()) ?? .default
        env["ANTIGRAVITY_LOG_LEVEL"] = proxyCfg.logLevel
        // Trust MITM proxy's CA cert for Go binaries (SSL_CERT_FILE) and Node.js (NODE_EXTRA_CA_CERTS)
        // SSL_CERT_FILE replaces the entire trust store for Go, so we must create a combined
        // bundle that includes both system root CAs AND the goproxy CA. Using goproxy CA alone
        // breaks TLS verification for all non-MITM traffic (e.g., OAuth to oauth2.googleapis.com).
        let caCertPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/antigravity/goproxy_ca.pem").path
        env["NODE_EXTRA_CA_CERTS"] = caCertPath

        // Ensure a valid combined CA bundle exists (system roots + goproxy CA) and inject it via
        // SSL_CERT_FILE. SSL_CERT_FILE REPLACES Go's entire trust store (it is not additive): if it
        // points at the goproxy CA alone, every real HTTPS endpoint (e.g. oauth2.googleapis.com)
        // fails with "x509: certificate signed by unknown authority". So we must always build a
        // bundle of SYSTEM roots + goproxy CA; if the system roots cannot be obtained we leave
        // SSL_CERT_FILE unset so Go falls back to the OS trust store (strictly safer than a
        // goproxy-only bundle). Detailed steps are logged for diagnostics.
        if let combinedCAPath = ensureCombinedCABundle() {
            env["SSL_CERT_FILE"] = combinedCAPath
        }

        config.environment = env
        config.createsNewApplicationInstance = true
        config.promptsUserIfNeeded = false

        do {
            let app = try await NSWorkspace.shared.openApplication(
                at: patchedAppURL,
                configuration: config
            )
            self.activeAppPID = app.processIdentifier
            return nil
        } catch {
            throw LaunchError.appBundleLaunchFailed("启动失败: \(error.localizedDescription)")
        }
    }

    // MARK: - Combined CA bundle management

    /// 校验合并信任库：必须真的含有一整套系统根证书，而不只是「两张证书」。
    ///
    /// 绝不能再用 `count >= 2` 判断：一个「login keychain 里两张用户证书 + goproxy CA」的
    /// 残缺包同样满足 >= 2，一旦被 `SSL_CERT_FILE` 指向，Go 组件会把所有真实 HTTPS 判成
    /// `x509: certificate signed by unknown authority`（首个命中就是
    /// `oauth2.googleapis.com/token`）。门槛对齐 Apple 系统根的实数量级。
    private func combinedBundleIsValid(_ path: String) -> Bool {
        FileSystemPaths.certificateCount(inFileAt: path) >= FileSystemPaths.minimumSystemRootCount
    }

    /// Ensure a valid combined CA bundle (system root CAs + goproxy CA) exists.
    ///
    /// Returns the path of the valid combined bundle (for the caller to inject as
    /// `SSL_CERT_FILE`), or `nil` when no valid bundle is available (caller should
    /// leave `SSL_CERT_FILE` unset so Go falls back to the OS trust store).
    ///
    /// SSL_CERT_FILE REPLACES Go's entire trust store (not additive). If we cannot obtain the
    /// system root CAs we MUST NOT set SSL_CERT_FILE at all — leaving it unset lets Go fall back
    /// to the OS trust store, which is strictly safer than pointing it at a goproxy-only bundle
    /// (which breaks every real HTTPS, e.g. oauth2.googleapis.com → "x509: unknown authority").
    ///
    /// Every resolution step is logged so field issues can be diagnosed from the Launcher log
    /// (which source supplied the roots, how many certs, and whether the bundle is valid).
    /// 确保合并信任库完整；细节与"绝不注入残缺包"的约束都在 CABundleService.ensure()。
    private func ensureCombinedCABundle() -> String? {
        CABundleService.ensure()
    }

    /// 清理应用的隔离属性，避免每次启动都需要输入密码
    private func clearQuarantineAttributes() throws {
        let appPath = FileSystemPaths.patchedApp.path

        _ = try? CommandRunner.run("/usr/bin/xattr", ["-d", "com.apple.quarantine", appPath])
        _ = try? CommandRunner.run("/usr/bin/xattr", ["-cr", appPath])

        let activeApp = FileSystemPaths.activeApp
        if activeApp == .antigravityIDE {
            let executablePath = FileSystemPaths.patchedApp
                .appendingPathComponent("Contents/MacOS/\(activeApp.executableName)").path
            _ = try? CommandRunner.run("/usr/bin/xattr", ["-cr", executablePath])
            _ = try? CommandRunner.run("/bin/chmod", ["+x", executablePath])
        }
    }

    /// 免修复直启：不改任何文件、不动签名，只在启动的这一刻把原版 App 接到本地网关上。
    ///
    /// 依据（已在 2.40.0 原件上验证）：`language_server` 是 Go 程序，代理解析顺序是
    /// **环境变量 → scutil 系统代理 → 直连**。Electron 主进程与它派生的 Go 子进程都继承
    /// 启动时的环境，所以 env 一旦写进去就精确压过系统代理，作用域仅这一个 App ——
    /// 不需要 dylib、不需要 FakeIP、不需要改 hosts、不需要系统代理。
    ///
    /// 三个变量各司其职：
    ///   HTTPS_PROXY/HTTP_PROXY → 模型请求进 18081
    ///   NO_PROXY              → 本机/内网/aTrust/Tailscale 段绝不进网关
    ///   SSL_CERT_FILE         → 网关 MITM 的信任库（替换语义，必须是系统根 + 网关 CA）
    ///
    /// 返回一句可直接写进日志的说明；网关不可达时抛错，由调用方决定是否回退普通启动。
    func launchOriginalAppWithGatewayEnvironment(settings: AppSettings? = nil) async throws -> String {
        let activeApp = FileSystemPaths.activeApp
        guard activeApp.targetType == .appBundle else {
            throw LaunchError.appBundleLaunchFailed("免修复直启只支持 App 类型目标")
        }

        let bundleURL = FileSystemPaths.targetApp
        guard FileManager.default.fileExists(atPath: bundleURL.path) else {
            throw LaunchError.appBundleLaunchFailed("目标应用不存在: \(bundleURL.path)")
        }

        // 同一 bundle 已有实例时必须先退出：macOS 会把启动请求转给旧实例，
        // 而旧实例没有这套环境变量，用户会以为「点了没反应」。
        if let running = runningOriginalInstance(of: bundleURL), running.processIdentifier != activeAppPID {
            throw LaunchError.appBundleLaunchFailed("目标应用已在运行（未接入网关），请先关闭再启动")
        }

        if let unhealthy = await gatewayUnreachableReason() {
            throw LaunchError.appBundleLaunchFailed(unhealthy)
        }

        prepareIDEProxySettings()

        var env = ProcessInfo.processInfo.environment
        // 继承来的代理变量一律清掉再重设：残留的 ALL_PROXY / 小写变体
        // 会让 Go 走与这里不一致的链路，排查时极难定位。
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy",
                    "DYLD_INSERT_LIBRARIES"] {
            env.removeValue(forKey: key)
        }
        for (key, value) in activeApp.environmentVariables {
            env[key] = value
        }
        env["NO_PROXY"] = Self.gatewayBypassList

        // SSL_CERT_FILE 是替换语义：只放网关 CA 会让 oauth2.googleapis.com 等真实站点全部
        // 校验失败。拿不到系统根时宁可不设，让 Go 回退系统信任库。
        if let combinedCAPath = ensureCombinedCABundle() {
            env["SSL_CERT_FILE"] = combinedCAPath
        }
        let goproxyCAPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/antigravity/goproxy_ca.pem").path
        if FileManager.default.fileExists(atPath: goproxyCAPath) {
            env["NODE_EXTRA_CA_CERTS"] = goproxyCAPath
        }

        let config = NSWorkspace.OpenConfiguration()
        config.arguments = activeApp.launchArguments
        config.environment = env
        config.createsNewApplicationInstance = true
        config.promptsUserIfNeeded = false

        do {
            let app = try await NSWorkspace.shared.openApplication(at: bundleURL, configuration: config)
            self.activeAppPID = app.processIdentifier
            let proxy = activeApp.environmentVariables["HTTPS_PROXY"] ?? "未设置"
            return "免修复直启：已注入 HTTPS_PROXY=\(proxy)，SSL_CERT_FILE=\(env["SSL_CERT_FILE"] != nil ? "已就绪" : "未找到合并信任库")"
        } catch {
            throw LaunchError.appBundleLaunchFailed("启动失败: \(error.localizedDescription)")
        }
    }

    /// IDE 走它自己的 `http.proxy` 设置（不读环境变量），启动前把三行合并进 settings.json。
    /// 失败不阻塞启动——但必须写日志，否则用户只会看到"IDE 连不上"而无从排查。
    private func prepareIDEProxySettings() {
        guard FileSystemPaths.activeApp == .antigravityIDE else { return }
        let outcome = IDEProxySettingsService.applyForInstalledIDE(
            gatewayHostPort: "127.0.0.1:\(Self.gatewayPort)"
        )
        switch outcome.status {
        case .applied, .alreadyConfigured:
            LauncherLogger.info("IDE 代理设置：\(outcome.message)")
        case .manualRequired, .failed:
            LauncherLogger.warn("IDE 代理设置未生效：\(outcome.message)")
        }

        // 写完不等于生效：启动后从网关日志里找「只有 IDE 会连」的主机来确认。
        // 拿不到证据就报「未知」，不报失败——瞬时连接没法用采样判死。
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/antigravity/mitm_proxy.log")
        let offset = IDEProxySettingsService.logSize(logURL)
        Task.detached(priority: .utility) {
            switch IDEProxySettingsService.confirmRoutingViaLog(logURL: logURL, offsetBeforeLaunch: offset) {
            case .some(true):
                LauncherLogger.info("IDE 已确认走本地网关")
            case .none:
                LauncherLogger.info("IDE 路由未自动确认（无 IDE 独有主机流量），可手动核对网关日志")
            default:
                break
            }
        }
    }

    /// 网关可达性检测：优先读 /__agl/health（能顺带确认网关是新版本），
    /// 老网关没有该接口时退化为端口探测。
    private func gatewayUnreachableReason() async -> String? {
        let port = Self.gatewayPort
        if let url = URL(string: "http://127.0.0.1:\(port)/__agl/health") {
            var request = URLRequest(url: url)
            request.timeoutInterval = 1.5
            if let (_, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse, http.statusCode == 200 {
                return nil
            }
        }
        // nc -z 端口关闭时返回非零，CommandRunner 会抛错 —— 抛错即不可达。
        if (try? CommandRunner.run("/usr/bin/nc", ["-z", "127.0.0.1", port])) == nil {
            return "本地网关 127.0.0.1:\(port) 未运行，请先启动网关"
        }
        return nil
    }

    private func runningOriginalInstance(of bundleURL: URL) -> NSRunningApplication? {
        guard let identifier = Bundle(url: bundleURL)?.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first
    }

    /// 原件（未修复版）当前是否在运行。
    ///
    /// 免修复直启起的是原件，所以「是否运行」不能靠修复版的 health 判断 ——
    /// 那份检查看的是 `X_Unlocked.app`，对原件永远返回「未修复」。
    func isOriginalAppRunning() -> Bool {
        guard FileSystemPaths.activeApp.targetType == .appBundle else { return false }
        return runningOriginalInstance(of: FileSystemPaths.targetApp) != nil
    }

    /// 关闭原件。先 terminate 让应用自己收尾，2 秒不退再强杀。
    func stopOriginalApp() {
        guard let app = runningOriginalInstance(of: FileSystemPaths.targetApp) else {
            activeAppPID = nil
            return
        }
        _ = app.terminate()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if runningOriginalInstance(of: FileSystemPaths.targetApp) == nil {
                activeAppPID = nil
                return
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        app.forceTerminate()
        activeAppPID = nil
    }

    func launchOriginalApp() async throws {
        let config = NSWorkspace.OpenConfiguration()
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "DYLD_INSERT_LIBRARIES")
        env.removeValue(forKey: "ANTIGRAVITY_CONFIG")
        config.environment = env
        config.createsNewApplicationInstance = true
        config.promptsUserIfNeeded = false

        let app = try await NSWorkspace.shared.openApplication(
            at: FileSystemPaths.targetApp,
            configuration: config
        )
        self.activeAppPID = app.processIdentifier
    }

    func stopManagedPatchedApp() {
        if FileSystemPaths.activeApp.targetType == .cliBinary {
            stopCLIProcesses()
            return
        }

        let allRunning = allRunningPatchedProcesses()
        guard !allRunning.isEmpty else {
            activeAppPID = nil
            return
        }

        // 1. 优雅退出主程序
        if let bundleID = patchedBundleIdentifier() {
            requestGracefulQuit(bundleIdentifier: bundleID)
        }

        // 2. terminate 主程序
        for app in allRunning {
            _ = app.terminate()
        }

        // 3. 等待 1.5 秒让进程自然退出
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            if allRunningPatchedProcesses().isEmpty {
                activeAppPID = nil
                return
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        // 4. 强制终止主程序及其进程组
        let remaining = allRunningPatchedProcesses()
        for app in remaining {
            let pid = app.processIdentifier
            // 杀掉整个进程组（Electron helpers 通常在同一个进程组）
            kill(-pid, SIGTERM)
        }

        // 5. 再等 0.5 秒
        var retry = allRunningPatchedProcesses()
        let forceDeadline = Date().addingTimeInterval(0.5)
        while Date() < forceDeadline {
            retry = allRunningPatchedProcesses()
            if retry.isEmpty {
                activeAppPID = nil
                return
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }

        // 6. 最后手段：SIGKILL 整个进程组 + helper bundle 清理
        for app in retry {
            kill(-app.processIdentifier, SIGKILL)
            _ = app.forceTerminate()
        }

        // 7. 清理所有 helper bundle ID 的残留进程
        terminateHelperProcesses()

        activeAppPID = nil
    }

    func isPatchedAppRunning() -> Bool {
        if FileSystemPaths.activeApp.targetType == .cliBinary {
            return isCLIProcessRunning()
        }
        return !allRunningPatchedProcesses().isEmpty
    }

    /// 当用户切换目标 app 时，清除上一个 app 的运行状态
    func resetForTargetChange() {
        activeAppPID = nil
    }

    func runtimeEnvironmentDescription() -> [String: String] {
        return [
            "DYLD_INSERT_LIBRARIES": FileSystemPaths.patchedApp
                .appendingPathComponent("Contents/Resources/libAntigravityTun.dylib").path,
            "ANTIGRAVITY_CONFIG": FileSystemPaths.userProxyConfigFile.path
        ]
    }

    /// 查找所有与 patched app 相关的运行进程（主程序 + helpers）
    private func allRunningPatchedProcesses() -> [NSRunningApplication] {
        let patchedPath = FileSystemPaths.patchedApp.standardizedFileURL.path

        var results: [NSRunningApplication] = []

        // 通过 bundle ID 查找主程序
        if let bundleID = patchedBundleIdentifier() {
            let matching = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            for app in matching {
                if let bundlePath = app.bundleURL?.standardizedFileURL.path {
                    if bundlePath == patchedPath {
                        results.append(app)
                    }
                }
            }
        }

        // 通过 activeAppPID 兜底（仅当 PID 对应的进程 bundle path 匹配当前 patched app）
        if results.isEmpty, let pid = activeAppPID,
           let app = NSRunningApplication(processIdentifier: pid) {
            if let bundlePath = app.bundleURL?.standardizedFileURL.path,
               bundlePath == patchedPath {
                results.append(app)
            }
        }

        // 查找 patched app 内部的 helper 进程（bundleURL 以 patchedPath 为前缀）
        for helperBundleID in FileSystemPaths.activeApp.helperBundleIdentifiers {
            let helpers = NSRunningApplication.runningApplications(withBundleIdentifier: helperBundleID)
            for helper in helpers {
                if let bundlePath = helper.bundleURL?.standardizedFileURL.path,
                   bundlePath.hasPrefix(patchedPath + "/") {
                    results.append(helper)
                }
            }
        }

        return results
    }

    /// 终止所有 helper bundle ID 对应的残留进程
    private func terminateHelperProcesses() {
        for helperBundleID in FileSystemPaths.activeApp.helperBundleIdentifiers {
            let helpers = NSRunningApplication.runningApplications(withBundleIdentifier: helperBundleID)
            for helper in helpers {
                _ = helper.forceTerminate()
            }
        }
    }

    private func patchedBundleIdentifier() -> String? {
        let infoURL = FileSystemPaths.patchedApp.appendingPathComponent("Contents/Info.plist")
        let dict = NSDictionary(contentsOf: infoURL) as? [String: Any]
        return dict?["CFBundleIdentifier"] as? String
    }

    private func requestGracefulQuit(bundleIdentifier: String) {
        let script = "tell application id \"\(bundleIdentifier)\" to quit"
        // 这里不读管道（不会撞缓冲死锁），但 osascript 会**同步等待**目标应用响应 quit：
        // 应用卡死或无响应时这行会一直挂住，把整个「停止」流程拖死。
        // 统一走 CommandRunner 拿 15s 超时，超时后由调用方的强杀逻辑收尾。
        _ = CommandRunner.captureIfAvailable("/usr/bin/osascript", ["-e", script], timeout: 15)
    }

    // MARK: - CLI process management

    private func launchCLISmokeTest(settings: AppSettings? = nil) async throws -> String {
        stopCLIProcesses()

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var env = ProcessInfo.processInfo.environment
                env.removeValue(forKey: "DYLD_INSERT_LIBRARIES")
                env.removeValue(forKey: "ANTIGRAVITY_CONFIG")

                // 走 CommandRunner：并发排空管道（CLI 失败时常把整个 stderr 栈打出来，
                // 先 waitUntilExit 再读会撞 64KB 管道上限而死锁），并带 60s 超时兜底。
                do {
                    let result = try CommandRunner.capture(
                        FileSystemPaths.patchedCLIWrapper.path,
                        FileSystemPaths.activeApp.cliVersionArgs,
                        timeout: 60,
                        environment: env
                    )
                    let output = (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)

                    if result.status == 0 {
                        continuation.resume(returning: output)
                    } else {
                        continuation.resume(throwing: LaunchError.cliSmokeTestFailed(output))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func stopCLIProcesses() {
        let activeApp = FileSystemPaths.activeApp
        let processNames = [activeApp.cliRealBinaryName, activeApp.executableName]
        for name in processNames {
            do {
                let result = try CommandRunner.run("/usr/bin/pgrep", ["-f", name])
                let pids = result.stdout
                    .split(separator: "\n")
                    .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
                for pid in pids {
                    if pid == getpid() { continue }
                    kill(pid, SIGTERM)
                }
            } catch {
                // pgrep returns non-zero when no matches — expected
            }
        }
        // Brief wait then force kill
        Thread.sleep(forTimeInterval: 0.5)
        for name in processNames {
            do {
                let result = try CommandRunner.run("/usr/bin/pgrep", ["-f", name])
                let pids = result.stdout
                    .split(separator: "\n")
                    .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
                for pid in pids {
                    if pid == getpid() { continue }
                    kill(pid, SIGKILL)
                }
            } catch { }
        }
        activeAppPID = nil
    }

    private func isCLIProcessRunning() -> Bool {
        do {
            let result = try CommandRunner.run("/usr/bin/pgrep", ["-f", FileSystemPaths.activeApp.cliRealBinaryName])
            return !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } catch {
            return false
        }
    }
}
