import Foundation
import AppKit

enum LauncherTab: Hashable {
    case overview
    case proxySettings
    case modelRouting
    case diagnostics
    case settings
}

struct MenuBarAppStatus {
    let app: TargetApp
    let isInstalled: Bool
    let isRunning: Bool
    let isPatched: Bool
    /// 该目标是否必须靠修复版（dylib 注入）才能接入网关。
    let needsPatch: Bool

    var statusText: String {
        if isRunning { return "运行中" }
        if !isInstalled { return "未安装" }
        if needsPatch { return isPatched ? "已就绪" : "需修复" }
        return "可直接启动"
    }
}

/// 一次性、自动消失的全局提示。
///
/// 重启网关、保存路由这类动作过去只把结果写进日志：点完按钮界面没有任何变化，
/// 用户只能去翻日志才知道成功还是失败。需要"点完就知道结果"的动作统一走这里，
/// 由 `LauncherToastOverlay` 在窗口底部渲染。
struct LauncherToast: Identifiable, Equatable {
    enum Kind: Equatable {
        case success
        case info
        case failure
    }

    let id = UUID()
    let kind: Kind
    let message: String
}

@MainActor
final class LauncherAppState: ObservableObject {
    @Published var selectedTab: LauncherTab = .overview
    @Published var isActivated: Bool = false
    @Published var status: AppStatus = .targetAppMissing
    @Published var appInfo: AppInfo?
    /// 免修复目标的原件是否在运行（决定操作区显示「启动应用」还是「关闭应用」）。
    @Published var originalAppRunning: Bool = false
    @Published var workflowItems: [LaunchWorkflowItem] = LaunchWorkflowStep.allCases.map {
        LaunchWorkflowItem(id: $0, state: .pending, detail: nil)
    }
    @Published var logLines: [String] = []
    private var allAppLogs: [TargetApp: [String]] = [:]
    @Published var isRunningWorkflow = false
    @Published var proxyConfigDraft: ProxyConfig = .default
    @Published var configStatusMessage: String?
    @Published var configErrorMessage: String?
    @Published var modelRoutingErrorMessage: String?
    /// 当前显示的全局提示；nil 表示没有提示。
    @Published var toast: LauncherToast?
    private var toastTask: Task<Void, Never>?

    @Published var modelRoutingConfig: ModelRoutingConfig = .default
    private var hasLoadedModelRoutingConfigs = false
    private let modelRoutingService = ModelRoutingService()
    @Published var settingsDraft: AppSettings = .default
    @Published var settingsStatusMessage: String?
    @Published var settingsErrorMessage: String?
    @Published var launcherVersionText: String = LauncherAppState.resolveLauncherVersion()
    @Published var releaseUpdateInfo: ReleaseUpdateInfo?
    @Published var releaseUpdateStatusMessage: String?
    @Published var releaseUpdateErrorMessage: String?

    @Published var allAppStatuses: [TargetApp: MenuBarAppStatus] = [:]

    /// 合并信任库（combined_ca.pem）的健康状态。
    /// 旧版本可能把坏路径烤进补丁包的 Info.plist / CLI wrapper，
    /// 这种状态只能靠「重新修复」消除，所以必须在首页主动提示。
    @Published var caBundleStatus: CABundleStatus?

    @Published var selectedApp: TargetApp = .antigravity {
        didSet {
            guard oldValue != selectedApp else { return }
            UserDefaults.standard.set(selectedApp.rawValue, forKey: "SelectedTargetApp")
            FileSystemPaths.activeApp = selectedApp
            launchService.resetForTargetChange()
            
            // 缓存旧应用的实时日志，并加载新应用的实时日志，实现应用级日志完全隔离
            allAppLogs[oldValue] = logLines
            logLines = allAppLogs[selectedApp] ?? []
            
            appendLog("---------- 切换到 \(selectedApp.displayName) ----------")
            refresh()
        }
    }

    init() {
        if let saved = UserDefaults.standard.string(forKey: "SelectedTargetApp"),
           let app = TargetApp(rawValue: saved) {
            self.selectedApp = app
            FileSystemPaths.activeApp = app
        }

        launchService.onAppTerminated = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.appendLog("修复版应用已退出")
                self.refresh()
            }
        }
    }

    private var hasLoadedProxyConfig = false
    private var lastReleaseCheckAt: Date?

    private let appDetectionService = AppDetectionService()
    private let patchService = PatchService()
    private let verificationService = PatchVerificationService()
    private let launchService = LaunchService()
    private let migrationService = MigrationService()
    private let proxyConfigService = ProxyConfigService()
    private let settingsService = AppSettingsService()
    private let patchedAppHealthService = PatchedAppHealthService()
    private let caBundleService = CABundleService()
    private let releaseUpdateService = ReleaseUpdateService()

    func refresh() {
        loadProxyConfig()
        loadModelRoutingConfigs()
        loadSettings()
        refreshStatusOnly()
    }

    /// 只重算「会随磁盘 / 进程变化」的状态，**不碰用户正在编辑的配置草稿**。
    ///
    /// 每个操作按钮（修复 / 启动 / 关闭 / 清理）执行结束后都会调用它，让界面自己
    /// 回到真实状态，而不是要用户手动点右上角刷新：
    ///  - 修复结束 → 补丁包与 `Info.plist` 变了，证书提示必须重算；
    ///  - 启动结束 → 启动路径会重建合并信任库，证书张数/来源也变了；
    ///  - 关闭/清理结束 → 补丁包可能被删，健康状态要重判。
    ///
    /// 之所以不在动作后直接调 `refresh()`：那条路径会 `loadSettings()` / `loadProxyConfig()`
    /// 用磁盘值覆盖 `settingsDraft` / `proxyConfigDraft`，用户没保存的编辑会被静默丢掉。
    ///
    /// - Parameter preservingError: 为 true 时，如果当前状态是操作刚写下的错误详情，
    ///   就不覆盖它（错误信息比"重新探测出来的状态"对用户更有用）。
    func refreshStatusOnly(preservingError: Bool = true) {
        caBundleStatus = caBundleService.inspect()
        refreshAllAppStatuses()
        originalAppRunning = launchService.isOriginalAppRunning()

        guard let app = appDetectionService.detectInstalledTargetApp() else {
            appInfo = nil
            status = .targetAppMissing
            return
        }

        appInfo = app

        let newStatus: AppStatus
        // 免修复目标根本不存在「修复版」这个概念：拿修复版的健康检查去判它，
        // 只会得到「未发现修复版」这种既不是错误、也说不清现在的状态。
        if !ProxyDeliveryMode.requiresDylibInjection(app: selectedApp, version: app.version) {
            newStatus = launchService.isOriginalAppRunning() ? .runningOriginal : .readyToLaunch
        } else {
            switch patchedAppHealthService.evaluate(targetVersion: app.version) {
            case .missing:
                newStatus = .needsPatch
            case .ready:
                newStatus = launchService.isPatchedAppRunning() ? .running : .patchedReady
            case .outdated:
                newStatus = .patchedAppOutdated
            case .repairRequired(let message):
                newStatus = .repairRequired(message)
            }
        }

        if preservingError, case .error = status { return }
        status = newStatus
    }

    func launchSpecificApp(_ app: TargetApp) {
        selectedApp = app
        refresh()
        launchPatchedAppOnly()
    }

    func patchSpecificApp(_ app: TargetApp) {
        selectedApp = app
        refresh()
        patchOnly()
    }

    func stopSpecificApp(_ app: TargetApp) {
        selectedApp = app
        stopPatchedAppOnly()
        refreshAllAppStatuses()
    }

    func patchOnly() {
        guard !isRunningWorkflow else { return }
        isRunningWorkflow = true

        Task {
            // 修复前预检查：代理连通性、磁盘空间、目标 App 占用
            let cfg = proxyConfigDraft.proxy
            let probeResult: ProxyProbeResult = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: ProxyConnectivityService().probe(host: cfg.host, port: cfg.port, type: cfg.type))
                }
            }
            if !probeResult.isOK {
                await MainActor.run {
                    appendLog("修复终止: 代理未连接 (\(probeResult.summary))，请先确保代理连通后再修复。")
                    status = .error("代理未连接: \(probeResult.summary)")
                    isRunningWorkflow = false
                }
                return
            }

            // 检查磁盘空间（需要至少 2GB）
            let diskCheckResult = await checkDiskSpace()
            if !diskCheckResult.ok {
                await MainActor.run {
                    appendLog("修复终止: \(diskCheckResult.message)")
                    status = .error(diskCheckResult.message)
                    isRunningWorkflow = false
                }
                return
            }

            await runWorkflow()
        }
    }

    private func checkDiskSpace() async -> (ok: Bool, message: String) {
        let result = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let home = FileManager.default.homeDirectoryForCurrentUser
                    let values = try home.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                    if let freeBytes = values.volumeAvailableCapacity {
                        let freeGB = Double(freeBytes) / 1_073_741_824.0
                        if freeGB < 2.0 {
                            cont.resume(returning: (false, "磁盘可用空间不足 (剩余 \(String(format: "%.1f", freeGB)) GB，需要至少 2 GB)"))
                            return
                        }
                    }
                    cont.resume(returning: (true, ""))
                } catch {
                    cont.resume(returning: (true, "")) // 无法检查时继续，不阻塞修复
                }
            }
        }
        return result
    }

    func launchPatchedAppOnly() {
        guard !isRunningWorkflow else { return }
        isRunningWorkflow = true

        let isCLI = selectedApp.targetType == .cliBinary
        appendLog(isCLI ? "验证 CLI 安装..." : "直接启动已修复的应用...")
        status = .launching

        Task {
            do {
                let cliOutput = try await launchService.launchPatchedApp(settings: settingsDraft)
                await MainActor.run {
                    if isCLI {
                        if let output = cliOutput, !output.isEmpty {
                            self.appendLog("\(self.selectedApp.displayName) 版本: \(output)")
                        }
                        self.appendLog("验证通过：\(self.selectedApp.displayName) 代理注入已就绪，可在终端使用 \(self.selectedApp.executableName) 命令。")
                        self.status = .patchedReady
                    } else {
                        self.appendLog("启动成功！")
                        self.status = .running
                    }
                    self.isRunningWorkflow = false
                    // 启动路径会重建合并信任库（ensure），证书状态必须重算
                    self.refreshStatusOnly()
                }
            } catch {
                await MainActor.run {
                    self.appendLog("\(isCLI ? "验证" : "启动")失败: \(error.localizedDescription)")
                    LauncherLogger.error("Direct launch failed: \(error)")
                    self.status = .error("\(isCLI ? "验证" : "启动")失败: \(error.localizedDescription)")
                    self.isRunningWorkflow = false
                    self.refreshStatusOnly()   // preservingError: 保留上面的错误详情
                }
            }
        }
    }

    /// 免修复直启：不写盘、不动签名，只在启动瞬间用环境变量把目标接到本地网关。
    /// 这是「用户只点一次启动」的那条路 —— 修复版只是可选加速项，不再是前置条件。
    func launchUnpatchedWithGateway() {
        guard !isRunningWorkflow else { return }
        isRunningWorkflow = true
        appendLog("免修复直启：准备通过环境变量接入本地网关...")
        status = .launching

        Task {
            do {
                let note = try await launchService.launchOriginalAppWithGatewayEnvironment(settings: settingsDraft)
                await MainActor.run {
                    self.appendLog(note)
                    self.appendLog("启动成功！模型映射已生效，目标应用未被修改。")
                    self.status = .runningOriginal
                    self.isRunningWorkflow = false
                    self.refreshStatusOnly()
                }
            } catch {
                await MainActor.run {
                    self.appendLog("免修复直启失败: \(error.localizedDescription)")
                    LauncherLogger.error("Env-only launch failed: \(error)")
                    self.status = .error("免修复直启失败: \(error.localizedDescription)")
                    self.isRunningWorkflow = false
                    self.refreshStatusOnly()
                }
            }
        }
    }

    /// 轻量刷新：只同步「原件是否在运行」。
    ///
    /// 不要在视图里 new 一个 LaunchService 来做这件事 —— 它的 init 会注册
    /// `willTerminate` 观察者，每 8 秒 new 一次就是持续泄漏观察者。
    func refreshOriginalAppRunning() {
        let running = launchService.isOriginalAppRunning()
        if running != originalAppRunning { originalAppRunning = running }
    }

    /// 关闭免修复直启起来的原件。与 stopPatchedAppOnly 分开：那个只认修复版副本，
    /// 对原件永远"什么也没关"，用户会以为按钮坏了。
    func stopOriginalApp() {
        guard !isRunningWorkflow else { return }
        isRunningWorkflow = true
        appendLog("正在关闭 \(FileSystemPaths.activeApp.displayName)...")

        Task {
            try? await runBlocking { self.launchService.stopOriginalApp() }
            let stillRunning = await MainActor.run { self.launchService.isOriginalAppRunning() }
            await MainActor.run {
                self.originalAppRunning = stillRunning
                self.appendLog(stillRunning ? "关闭失败：进程仍在运行" : "应用已关闭")
                self.isRunningWorkflow = false
                self.refreshStatusOnly()
            }
        }
    }

    func stopPatchedAppOnly() {
        guard !isRunningWorkflow else { return }

        isRunningWorkflow = true
        appendLog("正在关闭修复版应用...")

        Task {
            try? await runBlocking {
                self.launchService.stopManagedPatchedApp()
            }

            let stillRunning = await MainActor.run {
                self.launchService.isPatchedAppRunning()
            }

            if stillRunning {
                let message = "关闭失败：检测到修复版仍在运行"
                await MainActor.run {
                    self.appendLog(message)
                    self.status = .error(message)
                    self.isRunningWorkflow = false
                }
                return
            }

            await MainActor.run {
                self.appendLog("修复版已关闭")
                self.isRunningWorkflow = false
                self.refreshStatusOnly()
            }
        }
    }

    func clearLogs() {
        logLines.removeAll()
        allAppLogs[selectedApp] = [] // 同步清空当前应用的日志缓存

        let fm = FileManager.default
        var clearedTargets: [String] = []

        do {
            if fm.fileExists(atPath: FileSystemPaths.patchLogFile.path) {
                try fm.removeItem(at: FileSystemPaths.patchLogFile)
                clearedTargets.append("修复日志")
            }

            // Clean up dylib per-process log files (antigravity_proxy.{pid}.log)
            let configDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/antigravity")
            if let contents = try? fm.contentsOfDirectory(atPath: configDir.path) {
                let dylibLogs = contents.filter { $0.hasPrefix("antigravity_proxy.") && $0.hasSuffix(".log") }
                var removed = 0
                for file in dylibLogs {
                    let path = configDir.appendingPathComponent(file).path
                    // Only remove logs from processes that are no longer running
                    let pidStr = file
                        .replacingOccurrences(of: "antigravity_proxy.", with: "")
                        .replacingOccurrences(of: ".log", with: "")
                    if let pid = Int32(pidStr), pid > 0 {
                        if kill(pid, 0) != 0 {
                            // Process not running, safe to delete
                            try? fm.removeItem(atPath: path)
                            removed += 1
                        }
                    }
                }
                if removed > 0 {
                    clearedTargets.append("\(removed) 个 dylib 日志文件")
                }
            }

            if clearedTargets.isEmpty {
                appendLog("日志已清理：未发现可删除的日志文件")
            } else {
                appendLog("日志已清理：\(clearedTargets.joined(separator: "、"))")
            }
        } catch {
            appendLog("日志清理失败: \(error.localizedDescription)")
        }
    }

    func cleanEnvironment() {
        guard !isRunningWorkflow else { return }
        
        appendLog("开始清理运行环境（不含日志）...")
        status = .cleaning
        isRunningWorkflow = true
        
        Task {
            do {
                try await runBlocking {
                    let fm = FileManager.default

                    let report: (String) -> Void = { msg in
                        Task { @MainActor in self.appendLog(msg) }
                    }

                    if FileSystemPaths.activeApp.targetType == .cliBinary {
                        // CLI cleanup: remove patched directory and restore original symlink
                        let cliDir = FileSystemPaths.patchedCLIDir
                        if fm.fileExists(atPath: cliDir.path) {
                            try fm.removeItem(at: cliDir)
                            report("已移除 CLI 修复目录: \(cliDir.path)")
                        } else {
                            report("未发现 CLI 修复目录，跳过清理")
                        }

                        // Restore original binary from backup if it exists
                        let targetPath = FileSystemPaths.targetApp
                        let backupPath = targetPath.path + ".original"
                        if fm.fileExists(atPath: backupPath) {
                            if fm.fileExists(atPath: targetPath.path) || (try? targetPath.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                                try fm.removeItem(at: targetPath)
                            }
                            try fm.copyItem(at: URL(fileURLWithPath: backupPath), to: targetPath)
                            report("已还原原始 \(FileSystemPaths.activeApp.displayName) 二进制: \(backupPath)")
                        }
                    } else {
                        if fm.fileExists(atPath: FileSystemPaths.patchedApp.path) {
                            try fm.removeItem(at: FileSystemPaths.patchedApp)
                            report("已移除破解 App: \(FileSystemPaths.patchedApp.path)")
                        } else {
                            report("未发现破解 App，跳过清理")
                        }
                    }

                    let metaURL = FileSystemPaths.appSupportRoot.appendingPathComponent("patch_metadata.json")
                    if fm.fileExists(atPath: metaURL.path) {
                        try fm.removeItem(at: metaURL)
                        report("已移除元数据配置文件: \(metaURL.path)")
                    }
                }
                
                await MainActor.run {
                    self.appendLog("环境清理流程执行完毕！")
                    self.isRunningWorkflow = false
                    self.refreshStatusOnly()
                }
            } catch {
                await MainActor.run {
                    self.appendLog("清理失败: \(error.localizedDescription)")
                    self.status = .error("清理失败: \(error.localizedDescription)")
                    self.isRunningWorkflow = false
                }
            }
        }
    }



    func loadProxyConfig() {
        do {
            proxyConfigDraft = try proxyConfigService.loadForEditor()
            configErrorMessage = nil
            hasLoadedProxyConfig = true
        } catch {
            // 兜底：加载失败时使用默认值，提示用户编辑保存
            proxyConfigDraft = .default
            configErrorMessage = nil
            configStatusMessage = "首次使用，请编辑代理配置后保存"
            appendLog("代理配置初始化完成，使用默认值")
        }
    }

    func loadProxyConfigIfNeeded() {
        if !hasLoadedProxyConfig {
            loadProxyConfig()
        }
    }

    func loadModelRoutingConfigs() {
        do {
            modelRoutingConfig = try modelRoutingService.load()
            // 确保 Ollama / vLLM / LM Studio 三个本地模型服务卡片始终存在
            modelRoutingConfig.ensureBuiltinLocalProviders()
            modelRoutingErrorMessage = nil
            hasLoadedModelRoutingConfigs = true
        } catch {
            modelRoutingErrorMessage = "加载模型映射配置失败: \(error.localizedDescription)"
            appendLog("加载模型映射配置失败: \(error.localizedDescription)")
        }
    }

    func loadModelRoutingConfigIfNeeded() {
        if !hasLoadedModelRoutingConfigs {
            loadModelRoutingConfigs()
        }
    }

    /// Saves the model routing config.
    func saveCurrentModelRoutingConfig() {
        do {
            try modelRoutingService.save(modelRoutingConfig)
            modelRoutingErrorMessage = nil
            appendLog("模型映射配置已保存。")
        } catch {
            modelRoutingErrorMessage = "保存模型映射配置失败: \(error.localizedDescription)"
            appendLog("保存模型映射配置失败: \(error.localizedDescription)")
        }
    }

    func saveProxyConfig() {
        do {
            let result = try proxyConfigService.saveForNextPatch(proxyConfigDraft)
            configStatusMessage = "配置已保存"
            configErrorMessage = nil
            appendLog("代理配置已保存: \(result.userConfigPath)")
            showToast("代理配置已保存", kind: .success)
            // The Go gateway pins its upstream endpoint and routing mode at
            // launch, so saved changes only take effect after a restart. Do it
            // now instead of leaving the process dialing a dead port (every
            // request then fails as "502 Upstream error").
            ProxyManager.shared.restartIfRuntimeConfigChanged(to: proxyConfigDraft)
            // 上游端点/路由模式只在启动时读取，保存后必须重启才生效；结果同样要
            // 让用户看得见，而不是只能去翻日志。
            showToast("正在按新配置重启网关…", kind: .info, duration: 4)
            ProxyManager.shared.awaitGatewayHealth(timeout: 12) { [weak self] healthy in
                guard let self else { return }
                if healthy {
                    self.showToast("网关已按新配置重启并可用", kind: .success)
                } else {
                    self.showToast("网关重启后 18081 无响应，请到偏好设置手动重启", kind: .failure)
                }
            }
        } catch {
            configErrorMessage = "保存配置失败: \(error.localizedDescription)"
            appendLog("保存代理配置失败: \(error.localizedDescription)")
            showToast("代理配置保存失败：\(error.localizedDescription)", kind: .failure)
        }
    }

    func clearConfigStatusMessage() {
        configStatusMessage = nil
    }

    func loadSettings() {
        do {
            var loadedSettings = try settingsService.load()

            if loadedSettings.googleOAuthClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loadedSettings.googleOAuthClientID = OAuthConstants.bundledDefaultClientID
            }

            if loadedSettings.googleOAuthClientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loadedSettings.googleOAuthClientSecret = OAuthConstants.bundledDefaultClientSecret
            }

            if loadedSettings.releaseFeedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                loadedSettings.releaseFeedURL = AppSettings.default.releaseFeedURL
            }

            settingsDraft = loadedSettings
            isActivated = loadedSettings.isActivated
            settingsErrorMessage = nil
            applyDockIconSetting()
            checkLauncherUpdates(manual: false)
        } catch {
            settingsErrorMessage = "加载设置失败: \(error.localizedDescription)"
            appendLog("加载设置失败: \(error.localizedDescription)")
        }
    }

    func saveSettings() {
        do {
            settingsDraft.googleOAuthClientID = settingsDraft.googleOAuthClientID
                .trimmingCharacters(in: .whitespacesAndNewlines)
            settingsDraft.googleOAuthClientSecret = settingsDraft.googleOAuthClientSecret
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try settingsService.save(settingsDraft)
            applyDockIconSetting()
            settingsStatusMessage = "设置已保存"
            settingsErrorMessage = nil
            appendLog("设置已保存: \(FileSystemPaths.settingsFile.path)")
            showToast("设置已保存", kind: .success)
            checkLauncherUpdates(manual: false)
        } catch {
            settingsErrorMessage = "保存设置失败: \(error.localizedDescription)"
            settingsStatusMessage = nil
            appendLog("保存设置失败: \(error.localizedDescription)")
            showToast("设置保存失败：\(error.localizedDescription)", kind: .failure)
        }
    }

    private let validActivationCodes: Set<String> = [
        "QUctN0syTS05WDRQ",
        "QUctM044US02VDJX",
        "QUctNUoxTC04UjNZ",
        "QUctMk05Sy00UDdO",
        "QUctOFEzVC02VzFK"
    ]

    func verifyActivation(code: String) -> (success: Bool, message: String) {
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let encoded = Data(normalizedCode.utf8).base64EncodedString()
        if normalizedCode.isEmpty {
            return (false, "激活码不能为空")
        }
        
        if validActivationCodes.contains(encoded) {
            settingsDraft.isActivated = true
            isActivated = true
            saveSettings()
            return (true, "激活成功")
        } else {
            return (false, "激活码无效，请关注公众号获取正确激活码")
        }
    }

    func checkLauncherUpdates(manual: Bool, forceRefresh: Bool = false) {
        if !forceRefresh, !manual,
           let lastReleaseCheckAt,
           Date().timeIntervalSince(lastReleaseCheckAt) < 600 {
            return
        }

        let feedURL = settingsDraft.releaseFeedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if feedURL.isEmpty {
            if manual {
                releaseUpdateErrorMessage = "请先填写更新信息 URL"
                releaseUpdateStatusMessage = nil
            }
            return
        }

        let trustedHosts = settingsDraft.releaseFeedTrustedHosts
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        releaseUpdateStatusMessage = "正在检查 Launcher 更新..."
        releaseUpdateErrorMessage = nil
        lastReleaseCheckAt = Date()

        // Detect GitHub repo URL: supports "owner/repo", "github.com/owner/repo", "https://github.com/owner/repo"
        let githubRepo = parseGitHubRepo(from: feedURL)

        Task {
            do {
                let result: ReleaseUpdateInfo
                if let (owner, repo) = githubRepo {
                    result = try await releaseUpdateService.checkGitHubRepo(
                        owner: owner, repo: repo, currentVersion: launcherVersionText,
                        githubToken: settingsDraft.githubToken,
                        forceRefresh: forceRefresh
                    )
                } else {
                    result = try await releaseUpdateService.check(
                        currentVersion: launcherVersionText,
                        urlString: feedURL,
                        trustedHostPatterns: trustedHosts
                    )
                }
                releaseUpdateInfo = result

                if result.isUpdateAvailable {
                    if isReleaseVersionIgnored(result.latestVersion) {
                        releaseUpdateStatusMessage = "已忽略版本 \(result.latestVersion) 的提醒"
                    } else {
                        releaseUpdateStatusMessage = "发现新版本 \(result.latestVersion)"
                    }
                    appendLog("发现 Launcher 新版本: \(result.latestVersion)")
                } else {
                    releaseUpdateStatusMessage = "当前已是最新版本 (\(result.currentVersion))"
                    appendLog("Launcher 版本检查完成：已是最新版本")
                }
                releaseUpdateErrorMessage = nil
            } catch {
                if manual {
                    releaseUpdateErrorMessage = "更新检查失败: \(error.localizedDescription)"
                }
                releaseUpdateStatusMessage = nil
                appendLog("更新检查失败: \(error.localizedDescription)")
            }
        }
    }

    func isReleaseVersionIgnored(_ version: String) -> Bool {
        let ignored = settingsDraft.releaseIgnoredVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ignored.isEmpty else {
            return false
        }
        return ignored == version
    }

    func ignoreCurrentReleaseUpdate() {
        guard let latest = releaseUpdateInfo?.latestVersion, !latest.isEmpty else {
            return
        }

        settingsDraft.releaseIgnoredVersion = latest

        do {
            try settingsService.save(settingsDraft)
            settingsStatusMessage = "已忽略版本 \(latest) 的更新提醒"
            settingsErrorMessage = nil
            releaseUpdateStatusMessage = "已忽略版本 \(latest) 的提醒"
            releaseUpdateErrorMessage = nil
            appendLog("已忽略 Launcher 更新版本: \(latest)")
        } catch {
            settingsErrorMessage = "保存忽略版本失败: \(error.localizedDescription)"
            appendLog("保存忽略版本失败: \(error.localizedDescription)")
        }
    }

    func clearIgnoredReleaseVersion() {
        let previous = settingsDraft.releaseIgnoredVersion
        guard !previous.isEmpty else {
            return
        }

        settingsDraft.releaseIgnoredVersion = ""

        do {
            try settingsService.save(settingsDraft)
            settingsStatusMessage = "已恢复更新提醒"
            settingsErrorMessage = nil
            releaseUpdateStatusMessage = "已恢复更新提醒"
            releaseUpdateErrorMessage = nil
            appendLog("已恢复 Launcher 更新提醒")
        } catch {
            settingsDraft.releaseIgnoredVersion = previous
            settingsErrorMessage = "恢复更新提醒失败: \(error.localizedDescription)"
            appendLog("恢复更新提醒失败: \(error.localizedDescription)")
        }
    }


    func applyDockIconSetting() {
        if settingsDraft.hideDockIcon {
            NSApplication.shared.setActivationPolicy(.accessory)
        } else {
            NSApplication.shared.setActivationPolicy(.regular)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func refreshAllAppStatuses() {
        var statuses: [TargetApp: MenuBarAppStatus] = [:]
        for app in TargetApp.allCases {
            let previous = FileSystemPaths.activeApp
            FileSystemPaths.activeApp = app
            defer { FileSystemPaths.activeApp = previous }

            let isInstalled = appDetectionService.detectInstalledTargetApp() != nil
            let patchedExists: Bool = {
                if app.targetType == .cliBinary {
                    return FileManager.default.fileExists(atPath: FileSystemPaths.patchedCLIWrapper.path)
                }
                return FileManager.default.fileExists(atPath: FileSystemPaths.patchedApp.path)
            }()
            let version = ProxyDeliveryMode.installedVersion(of: FileSystemPaths.targetApp)
            let needsPatch = ProxyDeliveryMode.requiresDylibInjection(app: app, version: version)
            // 免修复目标跑的是原件，只看修复版会永远显示"未运行"。
            let isRunning = launchService.isPatchedAppRunning() || launchService.isOriginalAppRunning()

            statuses[app] = MenuBarAppStatus(
                app: app,
                isInstalled: isInstalled,
                isRunning: isRunning,
                isPatched: patchedExists,
                needsPatch: needsPatch
            )
        }
        allAppStatuses = statuses
    }

    private func runWorkflow() async {
        isRunningWorkflow = true
        resetWorkflow()
        status = .patching
        appendLog("开始执行修复流程")

        do {
            markStep(.detect, as: .running)
            guard let app = appDetectionService.detectInstalledTargetApp() else {
                markStep(.detect, as: .failed, detail: "未找到 \(selectedApp.defaultPath)")
                status = .targetAppMissing
                appendLog("失败: 未检测到原版应用 (\(selectedApp.displayName))")
                isRunningWorkflow = false
                return
            }
            appInfo = app
            markStep(.detect, as: .completed, detail: "\(app.version)")
            appendLog("检测到应用版本: \(app.version)")

            markStep(.migration, as: .running)
            try await runBlocking {
                try self.migrationService.migrateSandboxData()
            }
            markStep(.migration, as: .completed)
            appendLog("数据迁移完成")

            markStep(.patch, as: .running)
            try await runBlocking {
                try self.patchService.preparePatchedBundle(onProgress: { message in
                    Task { @MainActor in
                        self.appendLog(message)
                    }
                })
            }
            markStep(.patch, as: .completed)
            appendLog("修复包处理完成")

            markStep(.verify, as: .running)
            try await runBlocking {
                try self.verificationService.verifyPatchedResult()
            }
            markStep(.verify, as: .completed)
            appendLog("修复结果验证通过")

            markStep(.launch, as: .completed, detail: "待手动启动")
            status = .patchedReady
            appendLog("修复完成，可手动启动修复版")
        } catch {
            markCurrentRunningStepFailed(with: error.localizedDescription)
            status = .error("修复失败: \(error.localizedDescription)")
            appendLog("失败: \(error.localizedDescription)")

        }

        isRunningWorkflow = false
        // 修复会重写补丁包与 Info.plist（SSL_CERT_FILE 有无可能变化），必须重算证书状态。
        // 失败时 preservingError 会让上面的错误详情留在界面上。
        refreshStatusOnly()
    }

    private func runBlocking<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func resetWorkflow() {
        workflowItems = LaunchWorkflowStep.allCases.map {
            LaunchWorkflowItem(id: $0, state: .pending, detail: nil)
        }
    }

    private func markStep(_ step: LaunchWorkflowStep, as state: LaunchWorkflowStepState, detail: String? = nil) {
        guard let index = workflowItems.firstIndex(where: { $0.id == step }) else { return }
        workflowItems[index].state = state
        workflowItems[index].detail = detail
    }

    private func markCurrentRunningStepFailed(with detail: String) {
        guard let index = workflowItems.firstIndex(where: { $0.state == .running }) else { return }
        workflowItems[index].state = .failed
        workflowItems[index].detail = detail
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let timestamp = formatter.string(from: Date())
        logLines.append("[\(timestamp)] \(message)")
        if logLines.count > 1000 {
            logLines.removeFirst(logLines.count - 1000)
        }
        allAppLogs[selectedApp] = logLines // 同步将日志缓存更新到当前应用
    }

    /// Parse a GitHub repo URL into (owner, repo). Supports formats:
    /// - "owner/repo"
    /// - "github.com/owner/repo"
    /// - "https://github.com/owner/repo"
    private func parseGitHubRepo(from urlString: String) -> (String, String)? {
        var cleaned = urlString.trimmingCharacters(in: .whitespaces)
        // Strip protocol
        if let range = cleaned.range(of: "https://") {
            cleaned = String(cleaned[range.upperBound...])
        } else if let range = cleaned.range(of: "http://") {
            cleaned = String(cleaned[range.upperBound...])
        }
        // Strip host if present
        if cleaned.hasPrefix("github.com/") {
            cleaned = String(cleaned.dropFirst("github.com/".count))
        }
        // Strip trailing slash
        if cleaned.hasSuffix("/") {
            cleaned = String(cleaned.dropLast())
        }
        let parts = cleaned.split(separator: "/")
        guard parts.count == 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    nonisolated static func resolveLauncherVersion() -> String {
        // Try bundled version.txt first (release builds)
        if let url = Bundle.main.url(forResource: "version", withExtension: "txt"),
           let content = try? String(contentsOf: url, encoding: .utf8) {
            let version = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !version.isEmpty { return version }
        }

        // Try Resources/version.txt relative to launcher root (DEBUG / dev builds)
        let resourcesVersionURL = FileSystemPaths.launcherRoot
            .appendingPathComponent("Resources/version.txt")
        if let content = try? String(contentsOf: resourcesVersionURL, encoding: .utf8) {
            let version = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !version.isEmpty { return version }
        }

        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !version.isEmpty { return version }

        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           !build.isEmpty { return build }

        return "0.1.0-dev"
    }
    // MARK: - Transient toast

    /// 显示一条自动消失的全局提示。
    /// - Parameters:
    ///   - message: 面向用户的一行结论。
    ///   - kind: 成功/信息/失败，决定图标与颜色。
    ///   - duration: 停留秒数；失败提示默认留久一点。
    func showToast(_ message: String, kind: LauncherToast.Kind = .info, duration: TimeInterval? = nil) {
        toastTask?.cancel()
        let shown = LauncherToast(kind: kind, message: message)
        toast = shown
        let seconds = duration ?? (kind == .failure ? 9 : 6)
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.toast?.id == shown.id else { return }
            self.toast = nil
        }
    }

    /// 立即收起当前提示。
    func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

}
