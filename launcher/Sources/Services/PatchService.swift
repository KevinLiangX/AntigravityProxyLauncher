import Foundation
import CryptoKit

enum PatchServiceError: Error {
    case targetAppMissing
    case copyFailed
    case runtimeAssetMissing(String)
    case rollbackFailed(String)
}

extension PatchServiceError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .targetAppMissing:
            return "未找到 \(FileSystemPaths.targetApp.path)"
        case .copyFailed:
            return "复制原始二进制失败"
        case .runtimeAssetMissing(let name):
            return "缺少运行时资源: \(name)"
        case .rollbackFailed(let message):
            return "生成失败且回滚失败: \(message)"
        }
    }
}

/// 只做一件事：给 CLI 装一个代理 wrapper。
///
/// 3.0.0 里两个 Electron 目标都靠「启动时注入」接入网关（环境变量 / `http.proxy`），
/// 不落盘、不注入 dylib、不重签名，所以这里不再有 App Bundle 分支。
///
/// CLI 之所以还需要 wrapper：`agy` 是 Go 程序，只读 `ProxyFromEnvironment`，
/// 既不看系统代理（无 `scutil` 符号），也不接受我们改写它的启动方式 ——
/// 唯一能塞给它环境变量的地方就是它自己被调用的那一刻。
/// 因为只写环境变量，wrapper 里不再需要 DYLD_INSERT_LIBRARIES / codesign /
/// entitlements：官方更新覆盖二进制也不会让代理"静默失效"，最多是 wrapper 被覆盖。
final class PatchService {
    private let detection = AppDetectionService()

    private func report(_ message: String, onProgress: ((String) -> Void)?) {
        onProgress?(message)
        PatchLogWriter.append(message)
    }

    func detectInstalledTargetApp() -> AppInfo? {
        detection.detectInstalledTargetApp()
    }

    // MARK: - CLI wrapper

    func prepareProxyWrapper(onProgress: ((String) -> Void)? = nil) throws {
        PatchLogWriter.beginSession()

        guard FileSystemPaths.activeApp.targetType == .cliBinary else {
            throw PatchServiceError.runtimeAssetMissing("仅 CLI 目标需要 wrapper")
        }

        let fm = FileManager.default
        let cliDir = FileSystemPaths.patchedCLIDir
        let realBinary = FileSystemPaths.patchedCLIRealBinary
        let wrapper = FileSystemPaths.patchedCLIWrapper
        let userSymlink = FileSystemPaths.targetApp
        let backupPath = userSymlink.path + ".original"
        var wrapperCreated = false
        var symlinkReplaced = false

        func rollbackCLI() {
            report("wrapper 生成失败，正在回滚...", onProgress: onProgress)
            if wrapperCreated, fm.fileExists(atPath: wrapper.path) {
                try? fm.removeItem(at: wrapper)
            }
            if symlinkReplaced {
                if fm.fileExists(atPath: userSymlink.path)
                    || ((try? userSymlink.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false) {
                    try? fm.removeItem(at: userSymlink)
                }
                if fm.fileExists(atPath: backupPath), fm.isExecutableFile(atPath: backupPath) {
                    try? fm.copyItem(at: URL(fileURLWithPath: backupPath), to: userSymlink)
                    report("已还原 \(FileSystemPaths.activeApp.displayName) 原始二进制", onProgress: onProgress)
                } else {
                    report("⚠️ 无法还原原始二进制，请手动恢复 \(backupPath) -> \(userSymlink.path)", onProgress: onProgress)
                }
            }
            if fm.fileExists(atPath: cliDir.path) {
                try? fm.removeItem(at: cliDir)
            }
        }

        do {
            // 找"真二进制"：用户可见路径可能已经是上次生成的符号链接。
            let resolvedSource: URL = {
                let isSymlink = (try? userSymlink.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
                if isSymlink {
                    let target = userSymlink.resolvingSymlinksInPath()
                    if target.path == wrapper.path {
                        let backup = URL(fileURLWithPath: backupPath)
                        if fm.fileExists(atPath: backup.path), fm.isExecutableFile(atPath: backup.path) {
                            return backup
                        }
                    }
                    if fm.fileExists(atPath: target.path), fm.isExecutableFile(atPath: target.path) {
                        return target
                    }
                }
                let backup = URL(fileURLWithPath: backupPath)
                // 官方更新把符号链接换成了普通文件时，真二进制就是它本身。
                if fm.fileExists(atPath: userSymlink.path), fm.isExecutableFile(atPath: userSymlink.path) {
                    return userSymlink
                }
                if fm.fileExists(atPath: backup.path), fm.isExecutableFile(atPath: backup.path) {
                    return backup
                }
                return userSymlink
            }()

            guard fm.isExecutableFile(atPath: resolvedSource.path) else {
                throw PatchServiceError.runtimeAssetMissing(
                    "\(FileSystemPaths.activeApp.displayName) 原始二进制不可执行: \(resolvedSource.path)"
                )
            }

            let capturedVersion = detectInstalledTargetApp()?.version ?? "unknown"

            report("创建 wrapper 目录: \(cliDir.path)", onProgress: onProgress)
            try fm.createDirectory(at: cliDir, withIntermediateDirectories: true)

            report("准备真二进制: \(realBinary.path)", onProgress: onProgress)
            if resolvedSource.path != realBinary.path {
                // 「已存在就复用」是个陷阱：官方更新会把用户可见路径换成一个**更新的**
                // 普通文件，而我们的 agy-real 还是旧版。直接复用等于把用户悄悄降级。
                // 所以拿修改时间做判据：源比我们的副本新，就换成源的。
                let sourceDate = (try? resolvedSource.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let copyDate = (try? realBinary.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let needsRefresh = !fm.isExecutableFile(atPath: realBinary.path) || sourceDate > copyDate
                if needsRefresh {
                    report("复制真二进制: \(resolvedSource.path) → \(realBinary.lastPathComponent)", onProgress: onProgress)
                    if fm.fileExists(atPath: realBinary.path) {
                        try fm.removeItem(at: realBinary)
                    }
                    try fm.copyItem(at: resolvedSource, to: realBinary)
                } else {
                    report("\(realBinary.lastPathComponent) 已是最新，复用", onProgress: onProgress)
                }
            }

            // 官方自更新会在同目录留下 \`agy-real.<n>.old\`（每个几百 MB）。
            // 只在生成 wrapper 时清一次，避免它们无限堆积。
            if let leftovers = try? fm.contentsOfDirectory(atPath: cliDir.path) {
                let olds = leftovers.filter { $0.hasSuffix(".old") }
                for name in olds {
                    try? fm.removeItem(at: cliDir.appendingPathComponent(name))
                }
                if !olds.isEmpty {
                    report("清理 \(olds.count) 个更新残留（.old）", onProgress: onProgress)
                }
            }

            report("生成 wrapper: \(wrapper.path)", onProgress: onProgress)
            if fm.fileExists(atPath: wrapper.path) {
                try fm.removeItem(at: wrapper)
            }
            let realBinaryName = FileSystemPaths.activeApp.cliRealBinaryName
            let extraExports = FileSystemPaths.activeApp.cliWrapperEnvironment
                .sorted { $0.key < $1.key }
                .map { "export \($0.key)=\"\($0.value)\"" }
                .joined(separator: "\n")
            let wrapperContent = """
            #!/bin/bash
            # antigravity-proxy-wrapper — generated by Antigravity Proxy Launcher.
            # 重新生成请点「生成 wrapper」；不要手改。
            #
            # 这里只补环境变量，然后 exec 真二进制：CLI 是 Go 程序，
            # 只读 ProxyFromEnvironment，不读系统代理（没有 scutil），
            # 也不认 DYLD 注入 —— 所以不需要 dylib、不需要重签名。
            SCRIPT_PATH="$0"
            while [ -L "$SCRIPT_PATH" ]; do
                TARGET="$(readlink "$SCRIPT_PATH")"
                case "$TARGET" in
                    /*) SCRIPT_PATH="$TARGET" ;;
                    *)  SCRIPT_PATH="$(dirname "$SCRIPT_PATH")/$TARGET" ;;
                esac
            done
            SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"

            # 官方自动更新会把这个目录里的二进制换成官方构建，绕开我们的代理。
            \(extraExports)

            # 终端里来源不明的代理设置先清掉，再统一指向本地 MITM 网关。
            unset ALL_PROXY all_proxy
            export HTTPS_PROXY="http://127.0.0.1:18081"
            export HTTP_PROXY="http://127.0.0.1:18081"
            export NO_PROXY="127.0.0.1,localhost"

            # 让 Go / Node 信任 MITM CA。SSL_CERT_FILE 对 Go 是「替换」语义：
            # 一份残缺的合并包会让所有真实 HTTPS 报 unknown authority，
            # 所以先确认里面确实是一整套系统根（≥100 张）再导出。
            if [ -f "$HOME/.config/antigravity/combined_ca.pem" ]; then
                CA_COUNT=$(grep -c 'BEGIN CERTIFICATE' "$HOME/.config/antigravity/combined_ca.pem" 2>/dev/null | head -n 1)
                CA_COUNT=${CA_COUNT:-0}
                if [ "$CA_COUNT" -ge 100 ]; then
                    export SSL_CERT_FILE="$HOME/.config/antigravity/combined_ca.pem"
                fi
            fi
            if [ -f "$HOME/.config/antigravity/goproxy_ca.pem" ]; then
                export NODE_EXTRA_CA_CERTS="$HOME/.config/antigravity/goproxy_ca.pem"
            fi

            exec "$SCRIPT_DIR/\(realBinaryName)" "$@"
            """
            try wrapperContent.write(to: wrapper, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
            wrapperCreated = true

            // 用户可见路径 → wrapper（符号链接）
            report("更新符号链接: \(userSymlink.path) -> \(wrapper.path)", onProgress: onProgress)
            let isSymlink = (try? userSymlink.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false

            if !fm.fileExists(atPath: backupPath), fm.isExecutableFile(atPath: resolvedSource.path),
               resolvedSource.path != wrapper.path {
                try fm.copyItem(at: resolvedSource, to: URL(fileURLWithPath: backupPath))
                report("已备份原始二进制: \(backupPath)", onProgress: onProgress)
            }

            if fm.fileExists(atPath: userSymlink.path) || isSymlink {
                try fm.removeItem(at: userSymlink)
            }
            symlinkReplaced = true
            try fm.createSymbolicLink(at: userSymlink, withDestinationURL: wrapper)

            report("写入 patch 元数据", onProgress: onProgress)
            try persistPatchMetadata(targetVersion: capturedVersion)
        } catch {
            rollbackCLI()
            throw error
        }
    }

    func persistPatchMetadata(targetVersion: String? = nil) throws {
        try FileManager.default.createDirectory(
            at: FileSystemPaths.metadataRoot,
            withIntermediateDirectories: true
        )

        let appVersion: String
        if let targetVersion, !targetVersion.isEmpty {
            appVersion = targetVersion
        } else {
            appVersion = detectInstalledTargetApp()?.version ?? "unknown"
        }

        let configChecksum: String = {
            if let data = try? Data(contentsOf: FileSystemPaths.userProxyConfigFile) {
                return SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
            }
            return "unavailable"
        }()

        let metadata = PatchMetadata(
            launcherVersion: LauncherAppState.resolveLauncherVersion(),
            targetVersion: appVersion,
            patchedAt: Date(),
            dylibChecksum: "not-used",
            configChecksum: configChecksum
        )

        let safeVersion = appVersion.replacingOccurrences(of: "/", with: "_")
        let metadataURL = FileSystemPaths.metadataRoot
            .appendingPathComponent("launcher_patch_metadata_\(safeVersion).json")

        let data = try JSONEncoder.pretty.encode(metadata)
        try data.write(to: metadataURL)
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
