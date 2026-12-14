import Foundation
import OSLog

/// 读取合并信任库（`combined_ca.pem`）的实际健康状态，供首页提示与诊断页展示。
///
/// 这里只做**文件读取**，不起子进程、不重建：任何会被 `refresh()` 高频调用的路径
/// 都必须足够便宜。
struct CABundleService {

    /// 生成合并信任库时写下的元信息（来源 / 张数 / 时间）。
    static let metaFileName = "combined_ca.meta.json"

    private static var metaFileURL: URL {
        FileSystemPaths.combinedCAFile
            .deletingLastPathComponent()
            .appendingPathComponent(metaFileName)
    }

    func inspect() -> CABundleStatus {
        let path = FileSystemPaths.combinedCAFile.path
        let exists = FileManager.default.fileExists(atPath: path)
        let count = FileSystemPaths.certificateCount(inFileAt: path)
        let meta = Self.loadMetadata()
        let injection = patchedArtifactInjection()

        return CABundleStatus(
            path: path,
            certCount: count,
            source: meta?.source,
            generatedAt: meta?.generatedAt,
            patchedArtifactExists: patchedArtifactExists(),
            injected: injection.injected,
            injectionMode: injection.mode,
            fileExists: exists
        )
    }

    // MARK: - 元信息

    struct Metadata {
        let source: String
        let generatedAt: Date?
        let certCount: Int
    }

    static func loadMetadata() -> Metadata? {
        guard let data = try? Data(contentsOf: metaFileURL),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let source = root["source"] as? String else {
            return nil
        }
        let timestamp = (root["generated_at"] as? TimeInterval) ?? 0
        return Metadata(
            source: source,
            generatedAt: timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil,
            certCount: (root["cert_count"] as? Int) ?? 0
        )
    }

    /// 生成侧调用：把这次重建的来源记下来，供诊断页显示。
    static func writeMetadata(source: String, certCount: Int) {
        let payload: [String: Any] = [
            "source": source,
            "cert_count": certCount,
            "generated_at": Date().timeIntervalSince1970
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        try? FileManager.default.createDirectory(
            at: metaFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: metaFileURL, options: .atomic)
    }

    // MARK: - 补丁产物是否写死了 SSL_CERT_FILE

    /// 是否已经有落盘产物。
    ///
    /// 3.0.0 里 App 目标完全不落盘（启动时注入），只有 CLI 有 wrapper，
    /// 所以这个判断只对 CLI 有意义。
    private func patchedArtifactExists() -> Bool {
        FileManager.default.fileExists(atPath: FileSystemPaths.patchedCLIWrapper.path)
    }

    /// 补丁产物里的 `SSL_CERT_FILE` 注入情况。
    ///
    /// 两种注入方式风险完全不同，必须区分：
    ///  - **无条件**（`Info.plist` 的 `LSEnvironment`）：launchd 启动期强制生效，
    ///    包残缺时用户必然 x509，只能靠重新修复；
    ///  - **条件式**（CLI wrapper 先算张数再 export）：包残缺会自行跳过，不会毒化真实 HTTPS。
    private func patchedArtifactInjection() -> (injected: Bool, mode: CABundleStatus.InjectionMode) {
        let app = FileSystemPaths.activeApp
        // App 目标不落盘（启动时注入），唯一的落盘注入点就是 CLI wrapper。
        guard app.targetType == .cliBinary else { return (false, .none) }
        let wrapper = FileSystemPaths.patchedCLIWrapper
        guard let text = try? String(contentsOf: wrapper, encoding: .utf8) else {
            return (false, .conditional)
        }
        return (text.contains("SSL_CERT_FILE"), .conditional)
    }

    // MARK: - 重建合并信任库

    /// 串行化校验/重建。启动预热与「点启动」「点修复」都会调用这里，
    /// 并发进去会重复跑 `security find-certificate` 并让"重建完成"对调用方不可靠。
    private static let ensureLock = NSLock()

    private static let log = Logger(subsystem: "com.antigravity.proxylauncher", category: "CABundle")

    /// 确保合并信任库完整，返回可用路径；无法得到完整包时返回 nil（调用方据此决定是否注入）。
    ///
    /// 关键约束（写在这里免得以后又被"优化"掉）：
    ///
    ///  - 系统根来源必须有优先级，且**主源不成立就不能降级成 login keychain**：
    ///      1. `/etc/ssl/cert.pem`                （Homebrew / Xcode CLT，干净机器上没有）
    ///      2. `SystemRootCertificates.keychain`  （每台 macOS 都有，真正的权威来源）
    ///      3. `login.keychain-db`                （只作**补充**，绝不单独充当主源）
    ///    旧实现把 login keychain 当兜底主源，抽到的只是用户自己装的几张证书，
    ///    却仍能通过「>= 2 张」的有效性检查 → 毒化全部真实 HTTPS。
    ///
    ///  - 主源彻底失败时**什么都不写**，也不覆盖可能已经正确的旧包。
    @discardableResult
    static func ensure() -> String? {
        ensureLock.lock()
        defer { ensureLock.unlock() }

        let caCertPath = FileSystemPaths.goproxyCAFile.path
        let combinedCAPath = FileSystemPaths.combinedCAFile.path
        let path = combinedCAPath

        let needRegen = !FileManager.default.fileExists(atPath: path) || FileSystemPaths.certificateCount(inFileAt: path) < threshold
        if needRegen {
            log.info("Combined CA bundle missing or invalid; (re)generating (path=\(path))")
        }

        if needRegen, let goproxyCA = try? String(contentsOfFile: caCertPath, encoding: .utf8) {
            var systemRoots = ""
            var source = "none"

            if let systemCA = try? String(contentsOfFile: "/etc/ssl/cert.pem", encoding: .utf8),
               FileSystemPaths.certificateCount(inPEM: systemCA) >= threshold {
                systemRoots = systemCA
                source = "/etc/ssl/cert.pem"
            } else {
                log.info("/etc/ssl/cert.pem missing or incomplete; falling back to system keychain")
                // 直接跑 security（不走抛错封装），非零退出时也不会静默中断抽取
                let keychainRoots = runSecurityFindCerts(keychain: "/System/Library/Keychains/SystemRootCertificates.keychain")
                if FileSystemPaths.certificateCount(inPEM: keychainRoots) >= threshold {
                    systemRoots = keychainRoots
                    source = "SystemRootCertificates.keychain"
                }
            }

            let rootCount = FileSystemPaths.certificateCount(inPEM: systemRoots)
            log.info("System root CAs obtained: source=\(source) count=\(rootCount)")

            if systemRoots.isEmpty {
                // 主源彻底失败：绝不写「用户证书 + goproxy CA」这种残缺包，也绝不覆盖
                // 可能已经正确的旧包。
                log.error("No complete system root set obtained; combined bundle left untouched")
            } else {
                // login keychain 仅做补充（用户/企业自装根证书），失败不影响主源。
                let loginRoots = runSecurityFindCerts(keychain: "\(NSHomeDirectory())/Library/Keychains/login.keychain-db")
                if !loginRoots.isEmpty {
                    systemRoots += "\n" + loginRoots
                    source += " + login.keychain-db"
                }

                let combined = systemRoots + "\n" + goproxyCA
                let combinedCount = FileSystemPaths.certificateCount(inPEM: combined)
                do {
                    try combined.write(toFile: path, atomically: true, encoding: .utf8)
                    log.info("Combined CA bundle written (certs=\(combinedCount), source=\(source))")
                    writeMetadata(source: source, certCount: combinedCount)
                } catch {
                    log.error("Failed to write combined CA bundle: \(error.localizedDescription)")
                }
            }
        }

        // 只在**完整**时才返回路径；否则调用方不注入，Go 回退系统信任库。
        if FileSystemPaths.certificateCount(inFileAt: path) >= threshold {
            return path
        }
        log.warning("No valid combined CA bundle; SSL_CERT_FILE left unset (Go uses OS trust store)")
        return nil
    }

    private static var threshold: Int { FileSystemPaths.minimumSystemRootCount }

    /// 运行 `security find-certificate -a -p <keychain>` 并返回 PEM 输出。
    ///
    /// 走 `CommandRunner.captureIfAvailable`：输出由后台线程并发排空，不会因为
    /// PEM 超过管道缓冲（系统根约 400KB）而死锁；同时带超时，最坏情况也只是
    /// 少一个证书来源，不会把流程挂死。
    private static func runSecurityFindCerts(keychain: String) -> String {
        guard let result = CommandRunner.captureIfAvailable(
            "/usr/bin/security",
            ["find-certificate", "-a", "-p", keychain],
            timeout: 30
        ) else {
            log.error("security find-certificate 无法执行或超时 for \(keychain)")
            return ""
        }
        if result.status != 0 {
            let msg = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            log.error("security find-certificate exited \(result.status) for \(keychain)\(msg.isEmpty ? "" : ": \(msg)")")
            return ""
        }
        return result.stdout
    }
}
