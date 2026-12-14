import Foundation

/// 「修复」在 3.0.0 只剩一种形态：给 CLI 生成代理 wrapper。
/// 所以流程步骤也只有这些，不再有迁移沙盒数据 / 修复应用包 / 启动修复版。
enum LaunchWorkflowStep: String, CaseIterable, Identifiable {
    case detect = "检测 CLI"
    case wrapper = "生成代理 wrapper"
    case verify = "验证 wrapper"

    var id: String { rawValue }
}

enum LaunchWorkflowStepState {
    case pending
    case running
    case completed
    case failed
}

struct LaunchWorkflowItem: Identifiable {
    let id: LaunchWorkflowStep
    var state: LaunchWorkflowStepState
    var detail: String?

    var title: String {
        id.rawValue
    }
}
