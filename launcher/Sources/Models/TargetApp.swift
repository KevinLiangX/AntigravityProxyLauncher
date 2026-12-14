import Foundation

enum TargetType {
    case appBundle
    case cliBinary
}

enum TargetApp: String, Codable, CaseIterable, Identifiable {
    case antigravity
    case antigravityIDE
    case agy
    case codex

    var id: String { self.rawValue }

    var targetType: TargetType {
        switch self {
        case .antigravity, .antigravityIDE: return .appBundle
        case .agy, .codex: return .cliBinary
        }
    }

    var ideType: String {
        switch self {
        case .antigravity: return "ANTIGRAVITY"
        case .antigravityIDE: return "ANTIGRAVITY_IDE"
        case .agy: return "CLI"
        case .codex: return "CODEX"
        }
    }

    /// Source type for model routing categorization.
    /// - "google": Google-ecosystem apps (Antigravity, Antigravity IDE, Agy)
    /// - nil: not yet supported (Codex)
    var sourceType: String? {
        switch self {
        case .codex: return nil
        case .antigravity, .antigravityIDE, .agy: return "google"
        }
    }

    var iconName: String {
        switch self {
        case .antigravity: return "gauge.with.needle"
        case .antigravityIDE: return "macwindow.badge.plus"
        case .agy: return "terminal.fill"
        case .codex: return "cube.fill"
        }
    }

    var displayName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .antigravityIDE: return "Antigravity IDE"
        case .agy: return "Agy CLI"
        case .codex: return "Codex"
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .antigravity: return "com.google.antigravity"
        case .antigravityIDE: return "com.google.antigravity-ide"
        case .agy, .codex: return ""
        }
    }

    var defaultPath: String {
        switch self {
        case .antigravity: return "/Applications/Antigravity.app"
        case .antigravityIDE: return "/Applications/Antigravity IDE.app"
        case .agy: return "~/.local/bin/agy"
        case .codex: return "~/.local/bin/codex"
        }
    }

    /// 是否通过代理环境变量把流量导到 MITM 网关（进而需要 `SSL_CERT_FILE`）。
    ///
    /// 这是"补丁里该不该出现 SSL_CERT_FILE"的**唯一**判据，PatchService 与证书状态
    /// 判定必须共用它，否则会出现「状态说没注入、其实这个目标本来就不注入」的误报
    /// （历史反例：Gemini 目标走 dylib 内联拦截、从不经过 18081，现已整体移除）。
    var injectsProxyEnvironment: Bool {
        switch self {
        case .antigravity, .antigravityIDE:
            // Electron 拉起的 Go 组件（language_server / 内置 agy）注入不进去，只认环境变量
            return true
        case .agy, .codex:
            // CLI wrapper 里带条件 export
            return true
        }
    }

    var patchedName: String {
        switch self {
        case .antigravity: return "Antigravity_Unlocked.app"
        case .antigravityIDE: return "Antigravity IDE_Unlocked.app"
        case .agy: return "agy"
        case .codex: return "codex"
        }
    }

    var launchArguments: [String] {
        switch self {
        // Chromium/Electron flags. 原生 App（非 Electron）不能收这些参数：
        // `--use-mock-keychain` makes its OAuth layer use a volatile mock
        // keychain, so the stored Google account is never read and every launch
        // starts a brand-new sign-in (`signinStatus=noActiveAccount` →
        // `AuthCoordinator: No users configured, starting new OAuth flow`).
        // Only the Electron targets may receive these flags.
        case .antigravity, .antigravityIDE:
            return ["--use-mock-keychain", "--password-store=basic"]
        case .agy, .codex:
            return []
        }
    }

    var environmentVariables: [String: String] {
        switch self {
        case .antigravity, .antigravityIDE:
            // HTTPS_PROXY/HTTP_PROXY 指向本地 MITM 网关（18081），不是一个可有可无的
            // 便利项：Antigravity 的 language_server 是 Go 程序（hardened runtime、
            // Google 签名，无法通过 DYLD 注入代理），它只认环境变量。缺了这两行，
            // language_server 会直连 172.217.x.x:443 并报
            // `dial tcp ...: i/o timeout`（loadCodeAssist / listExperiments 全失败）。
            return [
                "ELECTRON_NO_UPDATER": "1",
                "SUDisableAutomaticChecks": "YES",
                "HTTPS_PROXY": "http://127.0.0.1:18081",
                "HTTP_PROXY": "http://127.0.0.1:18081",
                "NO_PROXY": "127.0.0.1,localhost"
            ]
        case .agy, .codex:
            return [:]
        }
    }

    /// The executable name inside Contents/MacOS/
    var executableName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .antigravityIDE: return "Electron"
        case .agy: return "agy"
        case .codex: return "codex"
        }
    }

    /// Helper bundle IDs that need to be terminated when stopping the app
    var helperBundleIdentifiers: [String] {
        switch self {
        case .antigravity:
            return [
                "com.google.antigravity.helper",
                "com.google.antigravity.helper.GPU",
                "com.google.antigravity.helper.Plugin",
                "com.google.antigravity.helper.Renderer"
            ]
        case .antigravityIDE:
            return [
                "com.google.antigravity-ide.helper"
            ]
        case .agy, .codex:
            return []
        }
    }

    // MARK: - App categorization

    /// All apps that are App Bundles (GUI apps)
    static var allAppBundles: [TargetApp] {
        allCases.filter { $0.targetType == .appBundle }
    }

    /// All apps that are CLI binaries
    static var allCLIApps: [TargetApp] {
        allCases.filter { $0.targetType == .cliBinary }
    }

    /// Apps that are currently supported (not coming soon)
    static var supportedApps: [TargetApp] {
        allCases.filter { $0.sourceType != nil }
    }

    // MARK: - CLI-specific properties

    /// Arguments to pass to the CLI binary to get its version string
    var cliVersionArgs: [String] {
        switch self {
        case .agy, .codex: return ["--version"]
        default: return []
        }
    }

    /// Extra environment variables exported by the CLI wrapper before exec'ing the real binary.
    ///
    /// `agy` ships a background auto-updater that rewrites files in its install
    /// directory. The downloaded build is notarized (hardened runtime, no
    /// `disable-library-validation`), so macOS silently ignores
    /// `DYLD_INSERT_LIBRARIES` for it and the tun injection disappears — the CLI
    /// then dials Google directly and login/API calls time out. The updater
    /// honours `AGY_CLI_DISABLE_AUTO_UPDATE`; CLI updates should instead go
    /// through the launcher's patch flow (which re-signs with our entitlements).
    var cliWrapperEnvironment: [String: String] {
        switch self {
        case .agy:
            return ["AGY_CLI_DISABLE_AUTO_UPDATE": "1"]
        case .antigravity, .antigravityIDE, .codex:
            return [:]
        }
    }

    /// The real binary name inside the patched CLI directory
    var cliRealBinaryName: String {
        switch self {
        case .agy: return "agy-real"
        case .codex: return "codex-real"
        default: return ""
        }
    }

    /// Relative path from home to the patched CLI directory
    var cliPatchedDirRelativePath: String {
        switch self {
        case .agy: return ".antigravity/antigravity/bin"
        case .codex: return ".antigravity/codex/bin"
        default: return ""
        }
    }
}
