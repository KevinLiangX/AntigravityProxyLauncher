import Foundation

struct LauncherDoctor {
    private let detection = AppDetectionService()
    private let health = CLIPatchHealthService()
    private let patch = PatchService()
    private let launch = LaunchService()
    private let settingsService = AppSettingsService()

    func run() -> Int32 {
        print("=== Antigravity Proxy Launcher Doctor ===")
        print("时间: \(Date())")
        print("目标路径: \(FileSystemPaths.targetApp.path)")
        print("wrapper 路径: \(FileSystemPaths.patchedCLIWrapper.path)")

        guard let app = detection.detectInstalledTargetApp() else {
            let failure = LauncherFailure(code: .targetAppMissing, message: "未检测到原版 App")
            print("错误: \(failure.formatted)")
            print("建议: 确保 \(FileSystemPaths.targetApp.path) 存在")
            return failure.codeValue
        }

        print("状态: 检测到原版 App")
        if app.bundleIdentifier.isEmpty {
            print("Bundle ID: N/A (CLI binary)")
        } else {
            print("Bundle ID: \(app.bundleIdentifier)")
        }
        print("Version: \(app.version)")
        if app.executableRelativePath.isEmpty {
            print("Executable: (CLI binary, no bundle)")
        } else {
            print("Executable: \(app.executableRelativePath)")
        }
        print("Architectures: \(app.architectures.joined(separator: ", "))")

        print("Doctor 检查完成。")
        return LauncherErrorCode.success.rawValue
    }


    /// `--verify`：只校验 CLI wrapper。
    ///
    /// 注意别再写成无条件 `return success`：`--verify` 是 CI 与发布检查用的唯一门闩，
    /// 一个永远返回成功的实现比没有这个命令更糟。
    func verifyPatchedAppFromCLI() -> Int32 {
        let version = AppDetectionService().detectInstalledTargetApp()?.version ?? "unknown"
        switch health.evaluate(targetVersion: version) {
        case .ready:
            print("wrapper 验证通过")
            return LauncherErrorCode.success.rawValue
        case .missing:
            print("wrapper 验证失败: 尚未生成（点「生成 wrapper」）")
        case .outdated:
            print("wrapper 验证失败: 记录版本与当前 CLI 不一致，请重新生成")
        case .repairRequired(let message):
            print("wrapper 验证失败: \(message)")
        }
        return LauncherErrorCode.verifyFailed.rawValue
    }

    /// 逐个目标（Antigravity / IDE / Gemini / agy）跑一遍健康检查。
    /// 对应「切换 tab 就提示需要修复」这类问题：单个目标看起来正常，
    /// 但换到另一个目标才暴露，必须一次性全查。
    func verifyAllTargetsFromCLI() -> Int32 {
        let saved = FileSystemPaths.activeApp
        defer { FileSystemPaths.activeApp = saved }

        var failed: [String] = []
        let health = CLIPatchHealthService()

        for app in TargetApp.allCases {
            FileSystemPaths.activeApp = app
            // 目标 App 根本没装：跳过，不算失败（否则每次全量检查都会红一片）。
            guard let info = AppDetectionService().detectInstalledTargetApp() else {
                let name = app.rawValue.padding(toLength: 16, withPad: " ", startingAt: 0)
                print("\(name) 未安装（已跳过）")
                continue
            }
            let version = info.version
            let verdict: String
            // 免修复目标没有「修复版」这一步：它装好且版本够新就算通过，
            // 拿 missing 判它会把正常环境报成失败。
            if !ProxyDeliveryMode.requiresProxyWrapper(app: app) {
                let name = app.rawValue.padding(toLength: 16, withPad: " ", startingAt: 0)
                print("\(name) v\(version.padding(toLength: 18, withPad: " ", startingAt: 0)) 免修复直启 (ready, no patch needed)")
                continue
            }
            switch health.evaluate(targetVersion: version) {
            case .missing:
                verdict = "已安装但未修复 (missing)"
                failed.append(app.rawValue)
            case .ready:
                verdict = "就绪 (ready)"
            case .outdated:
                verdict = "版本过期 (outdated)"
                failed.append(app.rawValue)
            case .repairRequired(let message):
                verdict = "需要修复: \(message)"
                failed.append(app.rawValue)
            }
            let name = app.rawValue.padding(toLength: 16, withPad: " ", startingAt: 0)
            print("\(name) v\(version.padding(toLength: 18, withPad: " ", startingAt: 0)) \(verdict)")
        }

        FileSystemPaths.activeApp = saved
        if failed.isEmpty {
            print("全部目标验证通过")
            return LauncherErrorCode.success.rawValue
        }
        print("以下目标未通过: \(failed.joined(separator: ", "))")
        return LauncherErrorCode.verifyFailed.rawValue
    }

    /// 按磁盘上的最新配置重启网关（等价于设置页「重启网关」）。
    /// 托管模式下会重建 LaunchAgent plist，因此上游代理变更是真正生效的。
    ///
    /// 注意：`ProxyManager.restartProxy` 的收尾工作在 main queue 上，
    /// 而 CLI 进程默认没有 main run loop —— 必须 dispatchMain() 才会执行。
    func restartGatewayFromCLI() -> Int32 {
        DispatchQueue.global(qos: .userInitiated).async {
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                ProxyManager.shared.restartProxy(reason: "CLI --restart-gateway") {
                    finished.signal()
                }
            }

            let waitResult = finished.wait(timeout: .now() + 30)
            guard waitResult != .timedOut else {
                print("重启网关超时")
                Darwin.exit(LauncherErrorCode.launchFailed.rawValue)
            }

            // 进程起来到真正 bind 有一小段间隔，稍等再探端口。
            Thread.sleep(forTimeInterval: 2)
            if MitmProxyService.isPortListening() {
                print("网关已重启，127.0.0.1:\(MitmProxyService.port) 监听正常")
                Darwin.exit(LauncherErrorCode.success.rawValue)
            }
            print("网关重启后未监听 127.0.0.1:\(MitmProxyService.port)")
            Darwin.exit(LauncherErrorCode.launchFailed.rawValue)
        }
        dispatchMain()
    }

    /// CLI 的 `--patch` 全流程：3.0.0 里只剩「给 CLI 生成代理 wrapper」。
    func patchAndLaunchFromCLI() -> Int32 {
        print("=== Antigravity Proxy Launcher CLI Patch Workflow ===")

        let doctorCode = run()
        if doctorCode != 0 {
            print("中止: doctor 检查未通过。")
            return doctorCode
        }

        do {
            print("[1/2] 生成代理 wrapper")
            try patch.prepareProxyWrapper(onProgress: { message in
                print("  - \(message)")
            })

            print("[2/2] 验证 wrapper")
            let version = AppDetectionService().detectInstalledTargetApp()?.version ?? "unknown"
            switch health.evaluate(targetVersion: version) {
            case .ready:
                print("CLI wrapper 就绪")
            case .missing:
                throw PatchServiceError.runtimeAssetMissing("wrapper 未生成")
            case .outdated:
                throw PatchServiceError.runtimeAssetMissing("wrapper 记录的版本与当前 CLI 不一致")
            case .repairRequired(let message):
                throw PatchServiceError.rollbackFailed(message)
            }

            print("完成：终端执行 \(FileSystemPaths.activeApp.executableName) 将自动走网关")
            return LauncherErrorCode.success.rawValue
        } catch {
            let failure = LauncherErrorMapper.map(error)
            print("CLI 全流程执行失败: \(failure.formatted)")
            return failure.codeValue
        }
    }

    private func runAsyncBlocking<T>(_ operation: @escaping () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<T, Error>?

        Task {
            do {
                outcome = .success(try await operation())
            } catch {
                outcome = .failure(error)
            }
            semaphore.signal()
        }

        semaphore.wait()
        return try outcome!.get()
    }
}
