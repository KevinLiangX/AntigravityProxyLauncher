import Foundation

/// 把 Antigravity IDE 接到本地网关（走 IDE 自己的代理设置，不碰系统代理、不用 dylib）。
///
/// 为什么需要单独一套：IDE 是 VS Code 分支，模型请求走 Electron/Chromium 网络栈，
/// **不读 `HTTPS_PROXY` 环境变量**（实测把它指向网关后网关零连接），只认
/// `http.proxy` 这一组 VS Code 设置。而主 App 的 Go 组件相反，只认环境变量。
/// 两条产品线因此不能共用一种注入方式。
///
/// 写入的三个键：
///   http.proxy           → 127.0.0.1:18081，只影响 IDE 自身
///   http.proxySupport    → override，强制用上面的代理而不是系统代理
///   http.proxyStrictSSL  → false，因为 Chromium 不认 SSL_CERT_FILE /
///                          NODE_EXTRA_CA_CERTS，要用网关的 MITM 只能关校验
///
/// `proxyStrictSSL: false` 的范围是「该 IDE 进程的所有 HTTPS」，这是明确取舍：
/// 代理只在 127.0.0.1 可达，风险面限于本机进程；换成系统钥匙串信任则会影响整机。
enum IDEProxySettingsService {
    enum Status: Equatable {
        case applied
        case alreadyConfigured
        /// settings.json 里有注释/尾逗号等 JSONC 语法，自动改写会破坏用户文件。
        case manualRequired(String)
        case failed(String)
    }

    struct Outcome {
        let status: Status
        let message: String
    }

    /// 实机验证过「写这三行就够」的 IDE 版本（session.setProxy 机制来源见 ProxyDeliveryMode）。
    static let verifiedMinVersion = "2.10.0"

    static let proxyKey = "http.proxy"
    static let proxySupportKey = "http.proxySupport"
    static let strictSSLKey = "http.proxyStrictSSL"

    /// IDE 的用户设置文件位置（VS Code 约定）。
    static func defaultSettingsURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Antigravity IDE/User/settings.json")
    }

    static func applyForInstalledIDE(gatewayHostPort: String) -> Outcome {
        apply(at: defaultSettingsURL(), gatewayHostPort: gatewayHostPort)
    }

    /// 合并写入。已有其它设置一律保留；写前备份为 `settings.json.agl.bak`。
    static func apply(at url: URL, gatewayHostPort: String) -> Outcome {
        let fm = FileManager.default
        let proxyValue = "http://\(gatewayHostPort)"

        var settings: [String: Any] = [:]
        if fm.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url) else {
                return Outcome(status: .failed("读取失败: \(url.path)"), message: "无法读取 IDE 设置文件")
            }
            if data.isEmpty {
                settings = [:]
            } else {
                guard let parsed = parseStrictJSON(data) else {
                    return Outcome(
                        status: .manualRequired(url.path),
                        message: "IDE 的 settings.json 含注释或非标准 JSON，未自动改写。请手动加入：\n"
                            + "\"http.proxy\": \"\(proxyValue)\",\n"
                            + "\"http.proxySupport\": \"override\",\n"
                            + "\"http.proxyStrictSSL\": false"
                    )
                }
                settings = parsed
            }
        }

        if settings[proxyKey] as? String == proxyValue,
           settings[proxySupportKey] as? String == "override",
           settings[strictSSLKey] as? Bool == false {
            return Outcome(status: .alreadyConfigured, message: "IDE 已配置为走本地网关")
        }

        settings[proxyKey] = proxyValue
        settings[proxySupportKey] = "override"
        settings[strictSSLKey] = false

        guard let output = serialize(settings) else {
            return Outcome(status: .failed("序列化失败"), message: "无法生成 settings.json 内容")
        }

        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: url.path) {
                // 每次都刷新备份：若沿用第一次的快照，用户在我们两次写入之间
                // 改过的设置会在回滚时被旧版本覆盖掉。
                let backup = url.appendingPathExtension("agl.bak")
                try? fm.removeItem(at: backup)
                try? fm.copyItem(at: url, to: backup)
            }
            try output.write(to: url, options: .atomic)
        } catch {
            return Outcome(status: .failed("写入失败: \(error.localizedDescription)"), message: "写入 IDE 设置失败")
        }

        return Outcome(status: .applied, message: "已写入 IDE 代理设置：\(proxyValue)")
    }

    /// 回滚到备份（存在时）；否则只删掉我们写入的三个键。
    static func revert(at url: URL = defaultSettingsURL()) -> Outcome {
        let fm = FileManager.default
        let backup = url.appendingPathExtension("agl.bak")

        guard fm.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              var settings = parseStrictJSON(data) else {
            // 解析不了（用户加了注释等）：退回整文件备份，至少能回到写前的状态。
            if fm.fileExists(atPath: backup.path) {
                _ = try? fm.removeItem(at: url)
                do {
                    try fm.copyItem(at: backup, to: url)
                    return Outcome(status: .applied, message: "已从备份恢复 IDE 设置")
                } catch {
                    return Outcome(status: .failed("恢复失败: \(error.localizedDescription)"), message: "恢复 IDE 设置失败")
                }
            }
            return Outcome(status: .failed("没有可回滚的设置"), message: "IDE 设置文件不存在或无法解析")
        }
        settings.removeValue(forKey: proxyKey)
        settings.removeValue(forKey: proxySupportKey)
        settings.removeValue(forKey: strictSSLKey)
        guard let output = serialize(settings) else {
            return Outcome(status: .failed("序列化失败"), message: "无法生成 settings.json 内容")
        }
        do {
            try output.write(to: url, options: .atomic)
            return Outcome(status: .applied, message: "已移除 IDE 代理设置")
        } catch {
            return Outcome(status: .failed("写入失败: \(error.localizedDescription)"), message: "写入 IDE 设置失败")
        }
    }

    /// 启动后确认：网关日志里是否出现了「只有 IDE 会连」的主机。
    ///
    /// 为什么不用 lsof 查 18081：IDE 走 Chromium Network Helper，连接是瞬时的，
    /// 采样十几轮都抓不到（实测 12 次全空），拿它判定必然误报。网关日志才是证据源。
    ///
    /// 返回 nil = 无法判定（日志里既没看到 IDE 主机，也没看到模型流量），
    /// 调用方应当报「未知」而不是「失败」。只认「确认」与「未知」，不猜失败。
    static func confirmRoutingViaLog(
        logURL: URL,
        offsetBeforeLaunch: UInt64,
        timeout: TimeInterval = 25
    ) -> Bool? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let delta = readLogTail(logURL, from: offsetBeforeLaunch),
               ideOnlyHosts.contains(where: { delta.contains($0) }) {
                return true
            }
            Thread.sleep(forTimeInterval: 2)
        } while Date() < deadline
        return nil
    }

    /// 只有 IDE 会请求、主 App 不会碰的主机。
    private static let ideOnlyHosts = [
        "antigravity-ide-auto-updater",
        "open-vsx.org",
        "marketplace.visualstudio.com"
    ]

    static func logSize(_ url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else { return 0 }
        return size.uint64Value
    }

    private static func readLogTail(_ url: URL, from offset: UInt64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // 日志可能被轮转或截断：offset 超出文件大小时从头读一段，避免漏判。
        let size = logSize(url)
        let start: UInt64 = offset <= size ? offset : (size > 64 * 1024 ? size - 64 * 1024 : 0)
        do {
            try handle.seek(toOffset: start)
            let data = handle.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }

    // MARK: - JSON 处理

    /// 严格 JSON 才自动改写：VS Code 的 settings.json 常带注释，
    /// 用宽松解析再整体重写会把注释与格式全部抹掉，属于破坏用户文件。
    private static func parseStrictJSON(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func serialize(_ settings: [String: Any]) -> Data? {
        try? JSONSerialization.data(
            withJSONObject: settings,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }
}
