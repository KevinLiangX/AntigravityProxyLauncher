import Foundation

enum CLIPatchHealth {
    case missing
    case ready
    case repairRequired(String)
}

/// 只检查 CLI wrapper 的健康度。
///
/// 3.0.0 起两个 Electron 目标都不落盘（启动时注入环境变量 / 写 `http.proxy`），
/// 所以「修复包是否存在、dylib 是否漂移、LSEnvironment 是否正确」这些判据整体退场：
/// 它们描述的那个东西已经不存在了。剩下的唯一可坏之处是 CLI 的 wrapper。
struct CLIPatchHealthService {
    /// 只判「结构上还能不能用」，不再比对元数据里的版本号。
    ///
    /// 3.0.0 的 wrapper 在 exec 前会自己比对真二进制的 mtime，源码比副本新就刷新
    /// （见 PatchService 的 agy-real 复用逻辑）。官方自动更新后，用户**什么都不用做**，
    /// 下次执行 `agy` 就已经是新版本——拿元数据里的旧版本号报「已过期」是假警报，
    /// 还会让 `--verify-all` 返回失败，把真的问题淹掉。
    func evaluate() -> CLIPatchHealth {
        let fm = FileManager.default
        let wrapper = FileSystemPaths.patchedCLIWrapper
        let realBinary = FileSystemPaths.patchedCLIRealBinary

        guard fm.fileExists(atPath: wrapper.path) else { return .missing }

        guard latestMetadata() != nil else {
            return .repairRequired("未找到 wrapper 元数据，请重新生成。")
        }

        guard fm.fileExists(atPath: realBinary.path) else {
            return .repairRequired("wrapper 目录缺少真二进制，请重新生成。")
        }

        guard fm.isExecutableFile(atPath: wrapper.path) else {
            return .repairRequired("wrapper 不可执行，请重新生成。")
        }

        guard isProxyWrapper(at: wrapper) else {
            return .repairRequired("CLI 入口已被官方更新覆盖，代理会失效，请重新生成。")
        }

        return .ready
    }

    /// 官方自动更新（或被手动重装）会把 `<dir>/agy` 换成官方构建。
    /// 3.0.0 的 wrapper 只写环境变量，所以判据也从"签名是否还能加载 dylib"退到
    /// "这个文件还是不是我们的脚本"。
    private func isProxyWrapper(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = handle.readData(ofLength: 512)
        guard let text = String(data: head, encoding: .utf8) else { return false }
        return text.hasPrefix("#!") && text.contains("antigravity-proxy-wrapper")
    }

    private func latestMetadata() -> PatchMetadata? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: FileSystemPaths.metadataRoot,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let candidates = files.filter { $0.lastPathComponent.hasPrefix("launcher_patch_metadata_") }
        let latest = candidates.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        guard let latest, let data = try? Data(contentsOf: latest) else { return nil }
        return try? JSONDecoder().decode(PatchMetadata.self, from: data)
    }
}
