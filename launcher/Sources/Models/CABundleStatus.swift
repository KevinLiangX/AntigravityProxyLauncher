import Foundation

/// 合并信任库（`combined_ca.pem`）的健康状态。
///
/// 背景：`SSL_CERT_FILE` 对 Go 是**替换**语义，所以这个文件必须真的是一整套系统根证书。
/// 历史上出现过两种坏状态，都会让用户看到
/// `Post "https://oauth2.googleapis.com/token": x509: certificate signed by unknown authority`：
///
///  1. **残缺包**：只抽到 `login.keychain-db` 里用户自己的几张证书（`count < 门槛`）；
///  2. **补丁包把坏路径烤进了 Info.plist**：Launcher 侧"无效就不注入"的安全回退
///     对已打补丁的 bundle 无效，因为 launchd 会照着 `LSEnvironment` 塞进去。
///
/// 第 2 种只能靠「重新修复」消除，所以必须在 UI 上主动提示，不能指望用户自己知道。
struct CABundleStatus {

    /// 落盘注入方式。3.0.0 只剩一种：CLI wrapper 里的条件注入。
    ///
    /// App 目标在启动瞬间注入（环境变量 / IDE 的 `http.proxy`），不写 Info.plist，
    /// 所以历史上那个「LSEnvironment 无条件注入 → 包残缺就毒化全部 HTTPS」的坑
    /// 已经不存在了。
    enum InjectionMode {
        /// 没有落盘注入（App 目标，或 CLI 还没生成 wrapper）
        case none
        /// 条件注入：CLI wrapper 里先 `grep -c` 算张数再决定 export。
        /// 包残缺时会自行跳过，**不会毒化真实 HTTPS**，只是缺自签 CA。
        case conditional
    }

    enum Severity {
        /// 一切正常
        case ok
        /// 包不完整，但注入是条件式的（或没有注入）——已安全回退，只是模型路由会缺 CA
        case notInjected
        /// 包完整，但补丁包没注入（典型成因：当初在包残缺时做的修复）
        case injectionMissing
        /// 包文件不存在（且该目标不依赖它）
        case missing
    }

    /// 文件路径
    let path: String
    /// 实际证书张数
    let certCount: Int
    /// 生成来源（`/etc/ssl/cert.pem` / `SystemRootCertificates.keychain` …），旧版本生成时为 nil
    let source: String?
    /// 生成时间（旧版本生成时为 nil）
    let generatedAt: Date?
    /// 补丁产物是否存在（不存在时不该提示"未注入"）
    let patchedArtifactExists: Bool
    /// 补丁产物里是否真的出现了 `SSL_CERT_FILE`（条件式或无条件的都算）
    let injected: Bool
    /// 注入方式（见 `InjectionMode`）
    let injectionMode: InjectionMode
    /// 包文件是否存在
    let fileExists: Bool

    /// 判定门槛（与 `CABundleService` / `PatchService` 共用同一个常量）
    var threshold: Int { FileSystemPaths.minimumSystemRootCount }

    var isBundleValid: Bool { certCount >= threshold }

    var severity: Severity {
        switch injectionMode {
        case .none:
            // 该目标不依赖这个文件
            return isBundleValid ? .ok : .missing

        case .conditional:
            guard patchedArtifactExists else { return .ok }
            guard fileExists, isBundleValid else { return .notInjected }
            return injected ? .ok : .injectionMissing
        }
    }

    /// 是否需要在首页挂提示
    var needsAttention: Bool {
        switch severity {
        case .notInjected, .injectionMissing: return true
        case .ok, .missing: return false
        }
    }

    var summary: String {
        switch severity {
        case .ok:
            return "证书信任库完整（\(certCount) 张）"
        case .missing:
            return "证书信任库不存在或不可用（该目标不依赖它）"
        case .notInjected:
            return "证书信任库不完整（\(certCount)/\(threshold) 张），已回退系统信任库"
        case .injectionMissing:
            return "信任库完整（\(certCount) 张），但补丁包未注入证书路径，重新修复可恢复"
        }
    }

    /// 诊断页"补丁包注入方式"一行的文案
    var injectionDescription: String {
        switch injectionMode {
        case .none:
            return "该目标不使用代理环境变量（无需注入）"
        case .conditional:
            return injected
                ? "CLI wrapper 条件注入（先校验张数再 export，包残缺会自行跳过）"
                : "未注入 wrapper"
        }
    }

    var sourceDescription: String {
        guard let source else { return "未知（旧版本生成）" }
        return source
    }
}
