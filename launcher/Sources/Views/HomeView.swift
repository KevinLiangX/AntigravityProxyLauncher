import AppKit
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var appState: LauncherAppState

    var body: some View {
        NavigationSplitView {
            List(selection: $appState.selectedTab) {
                Section("核心功能") {
                    NavigationLink(value: LauncherTab.overview) {
                        Label("运行状态", systemImage: "gauge.with.needle")
                    }
                    NavigationLink(value: LauncherTab.proxySettings) {
                        Label("代理设置", systemImage: "slider.horizontal.3")
                    }
                    NavigationLink(value: LauncherTab.modelRouting) {
                        Label("模型映射", systemImage: "arrow.triangle.branch")
                    }
                }

                Section("维护与设置") {
                    NavigationLink(value: LauncherTab.diagnostics) {
                        Label("系统诊断", systemImage: "stethoscope")
                    }
                    NavigationLink(value: LauncherTab.settings) {
                        Label("偏好设置", systemImage: "gearshape")
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .top, spacing: 0) {
                SidebarBrandHeader()
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SidebarStatusFooter()
            }
            .navigationSplitViewColumnWidth(min: 172, ideal: 196, max: 236)
        } detail: {
            switch appState.selectedTab {
            case .overview:
                OverviewView()
            case .proxySettings:
                ProxySettingsView()
            case .modelRouting:
                ModelRoutingView()
            case .diagnostics:
                DiagnosticsView()
            case .settings:
                SettingsView()
            }
        }
    }
}

// MARK: - Sidebar Brand

private struct SidebarBrandHeader: View {
    var body: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.9), Color.accentColor.opacity(0.62)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 26, height: 26)
            .shadow(color: Color.accentColor.opacity(0.28), radius: 4, y: 1)

            VStack(alignment: .leading, spacing: 1) {
                Text("Antigravity")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("Proxy Launcher")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }
}

// MARK: - Sidebar Status Footer

/// 侧边栏底部：本地网关与上游代理的实时健康胶囊 + 版本 / 更新入口。
private struct SidebarStatusFooter: View {
    @EnvironmentObject private var appState: LauncherAppState

    @State private var gatewayState: ProxyManager.GatewayState = .stopped
    @State private var gatewayRefreshed = false

    private let proxyManager = ProxyManager.shared
    private let gatewayPoller = Timer.publish(every: 8, on: .main, in: .common).autoconnect()

    private var updateInfo: ReleaseUpdateInfo? {
        guard let info = appState.releaseUpdateInfo,
              info.isUpdateAvailable,
              !appState.isReleaseVersionIgnored(info.latestVersion)
        else { return nil }
        return info
    }

    private var upstreamLabel: String {
        let cfg = appState.proxyConfigDraft.proxy
        let type = cfg.type.lowercased().contains("http") ? "HTTP" : "SOCKS5"
        return "\(type) \(cfg.host):\(cfg.port)"
    }

    var body: some View {
        VStack(spacing: 8) {
            Divider()
                .opacity(0.4)

            VStack(spacing: 6) {
                HealthPill(
                    icon: "network.badge.shield.half.filled",
                    title: "本地网关",
                    detail: gatewayState.isRunning ? gatewayLabel : "未运行",
                    color: gatewayState.isRunning ? .green : .secondary,
                    pulsing: gatewayState.isRunning
                )
                HealthPill(
                    icon: "antenna.radiowaves.left.and.right",
                    title: "上游代理",
                    detail: upstreamLabel,
                    color: .blue,
                    monospacedDetail: true
                )
            }
            .padding(.horizontal, 10)

            versionFooter
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
        }
        .background(.bar)
        .onAppear { refreshGateway() }
        .onReceive(gatewayPoller) { _ in
            refreshGateway()
            // 用户可能直接 Cmd+Q 或在 Dock 里退出：这里跟着刷一次，按钮才会从
            // 「关闭应用」翻回「启动应用」，而不是一直停在运行中。
            appState.refreshOriginalAppRunning()
        }
    }

    private var gatewayLabel: String {
        switch gatewayState {
        case .launchd(let pid):
            return pid.map { "launchd · pid \($0)" } ?? "launchd 托管"
        case .child(let pid):
            return "子进程 · pid \(pid)"
        case .stopped:
            return "未运行"
        }
    }

    private func refreshGateway() {
        proxyManager.gatewayStateAsync { state in
            gatewayState = state
            gatewayRefreshed = true
        }
    }

    @ViewBuilder
    private var versionFooter: some View {
        if let info = updateInfo {
            Menu {
                if let notes = info.notes, !notes.isEmpty {
                    Text("【更新日志】\n" + notes)
                        .font(.system(.caption, design: .monospaced))
                }
                Divider()
                Button("打开下载页面") {
                    if let urlString = info.downloadURL,
                       let url = URL(string: urlString) {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button("忽略此版本") {
                    appState.ignoreCurrentReleaseUpdate()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text("v\(appState.launcherVersionText) → v\(info.latestVersion)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.orange)
                    Spacer(minLength: 0)
                    Text("可更新")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.22), lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.plain)
        } else {
            HStack(spacing: 5) {
                Text("v\(appState.launcherVersionText)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if gatewayRefreshed {
                    Text("已就绪")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
        }
    }
}

/// 侧边栏健康胶囊（图标 + 标题 + 状态点 + 值）
private struct HealthPill: View {
    let icon: String
    let title: String
    let detail: String
    let color: Color
    var pulsing: Bool = false
    var monospacedDetail: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(color == .secondary ? Color.secondary : color)
                .frame(width: 12)

            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(detail)
                    .font(.system(size: 10, weight: .medium, design: monospacedDetail ? .monospaced : .default))
                    .foregroundStyle(.primary.opacity(0.82))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)

            ZStack {
                if pulsing {
                    Circle()
                        .fill(color.opacity(0.30))
                        .frame(width: 11, height: 11)
                }
                Circle()
                    .fill(color)
                    .frame(width: 5.5, height: 5.5)
            }
            .frame(width: 11, height: 11)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .help("\(title): \(detail)")
    }
}

// MARK: - Overview

private struct OverviewView: View {
    @EnvironmentObject private var appState: LauncherAppState
    @EnvironmentObject private var authViewModel: AuthViewModel

    @State private var showCleanEnvironmentConfirm = false
    @State private var showClearLogsConfirm = false
    @State private var justCopiedLogs = false
    @State private var isRefreshHovered = false
    @State private var isRefreshing = false
    @State private var proxyConnected = false
    @State private var isLogPanelExpanded = true

    private var refreshButtonFg: Color {
        if isRefreshing || isRefreshHovered { return .accentColor }
        return Color.primary.opacity(0.75)
    }
    private var refreshButtonBg: Color {
        if isRefreshing { return Color.accentColor.opacity(0.18) }
        if isRefreshHovered { return Color.accentColor.opacity(0.10) }
        return Color.primary.opacity(0.05)
    }

    private var statusColor: Color {
        switch appState.status {
        case .running, .runningOriginal, .patchedReady, .readyToLaunch:
            return .green
        case .patching, .launching, .cleaning:
            return .blue
        case .needsPatch, .patchedAppOutdated:
            return .orange
        case .targetAppMissing, .targetAppUnsupportedVersion, .error, .repairRequired:
            return .red
        }
    }

    private var statusSymbol: String {
        switch appState.status {
        case .running, .runningOriginal:
            return "checkmark.circle.fill"
        case .patchedReady:
            return "bolt.badge.clock.fill"
        case .patching, .launching, .cleaning:
            return "arrow.triangle.2.circlepath"
        case .error, .repairRequired:
            return "exclamationmark.triangle.fill"
        default:
            return "app.badge.checkmark.fill"
        }
    }

    private var isStatusPulsing: Bool {
        switch appState.status {
        case .patching, .launching, .cleaning: return true
        default: return false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LauncherTheme.sectionSpacing) {
                header

                heroCard

                metricsGrid

                if shouldShowWorkflow {
                    workflowStrip
                }

                logPanel

                Spacer(minLength: 6)
            }
            .padding(LauncherTheme.pagePadding)
        }
        .background(LauncherTheme.canvasBackground)
        .onAppear {
            Task { @MainActor in
                appState.refresh()
            }
        }
    }

    // MARK: Header

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                titleBlock
                Spacer(minLength: 10)
                appSwitcher(compact: false)
                refreshButton
            }

            VStack(alignment: .leading, spacing: 12) {
                titleBlock
                HStack(spacing: 10) {
                    appSwitcher(compact: true)
                    refreshButton
                }
            }
        }
    }

    private var titleBlock: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.18), Color.accentColor.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 1)
                Image(systemName: "gauge.with.needle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 3) {
                Text("运行状态")
                    .font(.system(size: 20, weight: .bold))
                Text("管理底层代理注入状态与核心资源余量")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 目标应用切换器：每个目标带实时状态呼吸点（运行中 / 可直接启动 / 已就绪 / 需修复 / 未安装）
    private func appSwitcher(compact: Bool) -> some View {
        HStack(spacing: 3) {
            let apps = TargetApp.allCases.filter { $0 != .codex }
            ForEach(apps, id: \.id) { app in
                let isComingSoon = (app.sourceType == nil)
                let status = appState.allAppStatuses[app]
                let isSelected = appState.selectedApp == app

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        appState.selectedApp = app
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor(for: status))
                            .frame(width: 5.5, height: 5.5)

                        Image(systemName: app.iconName)
                            .font(.system(size: 10.5, weight: .medium))

                        if !compact {
                            Text(app.displayName)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, compact ? 7 : 9)
                    .padding(.vertical, 5)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(0.7))
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isSelected ? Color.accentColor.opacity(0.26) : Color.clear, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(appState.isRunningWorkflow || isComingSoon)
                .opacity(isComingSoon ? 0.4 : 1.0)
                .help(isComingSoon ? "随后版本支持" : (status?.statusText ?? "未安装"))
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .fixedSize()
    }

    /// 目标切换器上的状态点：
    /// 绿=运行中，青=免修复就绪（点了就能用），蓝=修复版已就绪，
    /// 橙=装了但还差一步（需要修复），灰=未安装。
    private func statusColor(for status: MenuBarAppStatus?) -> Color {
        guard let status else { return Color.secondary.opacity(0.35) }
        if status.isRunning { return .green }
        if !status.isInstalled { return Color.secondary.opacity(0.35) }
        if !status.needsPatch { return .teal }
        if status.isPatched { return .blue }
        return .orange
    }

    private var refreshButton: some View {
        Button(action: {
            isRefreshing = true
            appState.refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                isRefreshing = false
            }
        }) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(refreshButtonFg)
                .frame(width: 28, height: 28)
                .background(refreshButtonBg, in: Circle())
                .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                .animation(
                    isRefreshing
                        ? .linear(duration: 0.6).repeatCount(1, autoreverses: false)
                        : .easeOut(duration: 0.2),
                    value: isRefreshing
                )
        }
        .buttonStyle(.plain)
        .disabled(appState.isRunningWorkflow || isRefreshing)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isRefreshHovered = hovering
            }
        }
        .help(isRefreshing ? "刷新中…" : "刷新状态")
    }

    // MARK: Hero

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [statusColor.opacity(0.22), statusColor.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(statusColor.opacity(0.28), lineWidth: 1)
                    Image(systemName: statusSymbol)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(statusColor)
                        .rotationEffect(.degrees(isStatusPulsing ? 360 : 0))
                        .animation(
                            isStatusPulsing
                                ? .linear(duration: 1.4).repeatForever(autoreverses: false)
                                : .default,
                            value: isStatusPulsing
                        )
                }
                .frame(width: 46, height: 46)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(appState.selectedApp.displayName)
                            .font(.system(size: 17, weight: .bold))
                        Text(appState.selectedApp.targetType == .cliBinary ? "CLI" : "App")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }

                    Text(appState.status.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(statusColor)

                    Text(appState.status.description)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                StatusDotBadge(
                    text: appState.status.title,
                    color: statusColor,
                    pulsing: isStatusPulsing
                )
                .padding(.top, 2)
            }

            Divider()
                .opacity(0.5)

            HStack(alignment: .top, spacing: 18) {
                if let app = appState.appInfo {
                    VStack(alignment: .leading, spacing: 8) {
                        if appState.selectedApp.targetType != .cliBinary {
                            HeroMetaRow(label: "Bundle ID", value: app.bundleIdentifier, mono: true)
                        }
                        HeroMetaRow(label: "环境版本", value: app.version)
                        HeroMetaRow(
                            label: "官方原版",
                            value: app.appPath,
                            mono: true,
                            action: app.appPath.hasPrefix("/") ? { revealInFinder(app.appPath) } : nil
                        )
                        let patchedExists = FileManager.default.fileExists(atPath: FileSystemPaths.patchedApp.path)
                        HeroMetaRow(
                            label: "解锁版",
                            value: patchedExists ? FileSystemPaths.patchedApp.path : "(未生成 / 已清理)",
                            mono: true,
                            secondary: !patchedExists,
                            action: patchedExists ? { revealInFinder(FileSystemPaths.patchedApp.path) } : nil
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: 10) {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 22))
                            .foregroundStyle(.secondary.opacity(0.5))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("未检测到目标应用")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text("请先安装 \(appState.selectedApp.displayName)，然后点击刷新")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider()
                    .frame(height: 74)
                    .opacity(0.5)

                actionColumn
                    .frame(width: 236, alignment: .leading)
            }

            if !proxyConnected, appState.appInfo != nil {
                InlineBannerView(
                    style: .warning,
                    message: "代理未连通：请先在「代理设置」中点击「检测」，确认节点可用后再修复。"
                )
            }

            if let ca = appState.caBundleStatus, ca.needsAttention {
                InlineBannerView(
                    style: ca.severity == .needsRepair ? .danger : .warning,
                    message: ca.summary
                ) {
                    switch ca.severity {
                    case .needsRepair, .injectionMissing:
                        Button(ca.severity == .needsRepair ? "立即重新修复" : "重新修复") {
                            appState.patchOnly()
                        }
                        .secondaryActionStyle()
                        .disabled(appState.isRunningWorkflow || !proxyConnected)
                    default:
                        EmptyView()
                    }
                }
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            LauncherTheme.cardBackground,
                            LauncherTheme.cardBackground.opacity(0.92)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .shadow(color: .black.opacity(0.05), radius: 10, x: 0, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(statusColor.opacity(0.18), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var actionColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("快捷操作")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            if appState.appInfo != nil && !isAppInfoCurrent {
                // 切换目标的过渡帧：还没拿到新目标的信息，先不给按钮，
                // 否则会先画一遍上一个应用的按钮再跳变。
                Label("正在读取目标应用信息…", systemImage: "hourglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
            } else if appState.appInfo != nil {
                if appState.selectedApp.targetType == .cliBinary {
                    // CLI：wrapper 注入是唯一通道，保持「先修复再验证」。
                    if appState.status == .running {
                        Button {
                            appState.stopPatchedAppOnly()
                        } label: {
                            ButtonLabel(icon: "stop.circle", text: "终止进程")
                                .frame(maxWidth: .infinity)
                        }
                        .dangerActionStyle()
                        .disabled(appState.isRunningWorkflow)
                    } else if appState.status == .patchedReady {
                        Button {
                            appState.launchPatchedAppOnly()
                        } label: {
                            ButtonLabel(icon: "play.circle.fill", text: "验证安装")
                                .frame(maxWidth: .infinity)
                        }
                        .successActionStyle()
                        .disabled(appState.isRunningWorkflow)
                    }
                    patchedAppButton(label: "修复应用", disabled: appState.isRunningWorkflow || !proxyConnected)
                    cleanEnvironmentButton
                } else if !needsPatch {
                    // 免修复目标（≥2.39 的 Antigravity、以及 IDE）：启动/关闭都针对原件，
                    // 不产生修复产物，所以这里既没有「修复」也没有「清理环境」——
                    // 摆出来只会让用户以为必须先修一遍。
                    if appState.originalAppRunning {
                        Button {
                            appState.stopOriginalApp()
                        } label: {
                            ButtonLabel(icon: "stop.circle", text: "关闭应用")
                                .frame(maxWidth: .infinity)
                        }
                        .dangerActionStyle()
                        .disabled(appState.isRunningWorkflow)
                        .help("关闭当前运行的原件（免修复直启起的就是它）")
                    } else {
                        Button {
                            appState.launchUnpatchedWithGateway()
                        } label: {
                            ButtonLabel(icon: "play.circle.fill", text: "启动应用")
                                .frame(maxWidth: .infinity)
                        }
                        .successActionStyle()
                        .disabled(appState.isRunningWorkflow || !proxyConnected)
                        .help("启动时注入网关配置，仅该进程生效；不修改目标应用任何文件")
                    }

                    repairNotNeededHint

                    // 免修复目标不产生修复产物，所以平时不摆「清理环境」；
                    // 但 2.x 留下的修复副本可能还在盘上，只有它真的存在时才露出入口。
                    if appState.allAppStatuses[appState.selectedApp]?.isPatched == true {
                        cleanEnvironmentButton
                    }

                    Label(appState.originalAppRunning ? "运行中：点「关闭应用」即可退出" : "点「启动应用」即可，无需修复",
                          systemImage: "checkmark.seal")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .labelStyle(.titleAndIcon)
                } else {
                    // 需要 dylib 注入的目标（<2.39）：只有修复版这条路。
                    if appState.status == .running {
                        Button {
                            appState.stopPatchedAppOnly()
                        } label: {
                            ButtonLabel(icon: "stop.circle", text: "关闭应用")
                                .frame(maxWidth: .infinity)
                        }
                        .dangerActionStyle()
                        .disabled(appState.isRunningWorkflow)
                    } else if appState.status == .patchedReady {
                        Button {
                            appState.launchPatchedAppOnly()
                        } label: {
                            ButtonLabel(icon: "play.circle.fill", text: "启动修复版")
                                .frame(maxWidth: .infinity)
                        }
                        .successActionStyle()
                        .disabled(appState.isRunningWorkflow)
                    }

                    patchedAppButton(label: "修复应用", disabled: appState.isRunningWorkflow || !proxyConnected)
                    cleanEnvironmentButton

                    Text("该版本不读环境变量代理，必须先修复才能接入网关。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("安装目标应用后，这里会出现一键修复与启动入口。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }

    // MARK: Metrics (Bento)

    private var metricsGrid: some View {
        HStack(alignment: .top, spacing: 12) {
            metricCard(
                icon: "antenna.radiowaves.left.and.right",
                iconColor: .blue,
                title: "代理连通性",
                subtitle: "上游节点实时探测"
            ) {
                ProxyStatusInfo(proxyConnected: $proxyConnected)
            }

            metricCard(
                icon: "arrow.triangle.branch",
                iconColor: .purple,
                title: "模型映射",
                subtitle: "AI 接口跨厂商转译"
            ) {
                MitmToggleRow()
            }

            metricCard(
                icon: "checkmark.shield.fill",
                iconColor: caTint,
                title: "证书信任库",
                subtitle: "MITM CA 与系统根合并"
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(appState.caBundleStatus?.summary ?? "尚未生成信任库")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(appState.caBundleStatus?.severity == .ok ? Color.primary : caTint)
                        .fixedSize(horizontal: false, vertical: true)

                    if let ca = appState.caBundleStatus {
                        Text("\(ca.certCount) / 门槛 \(ca.threshold) 张")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var caTint: Color {
        guard let ca = appState.caBundleStatus else { return .secondary }
        switch ca.severity {
        case .ok: return .green
        case .missing, .notInjected, .injectionMissing: return .orange
        case .needsRepair: return .red
        }
    }

    private func metricCard<Content: View>(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionCardHeader(
                icon: icon,
                iconColor: iconColor,
                title: title,
                subtitle: subtitle
            )

            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .fill(LauncherTheme.cardBackground)
                .shadow(color: .black.opacity(0.04), radius: 6, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(LauncherTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: Workflow strip

    private var shouldShowWorkflow: Bool {
        appState.isRunningWorkflow || appState.workflowItems.contains { $0.state != .pending }
    }

    private var workflowStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "checklist")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                Text("流程进度")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                let done = appState.workflowItems.filter { $0.state == .completed }.count
                Text("\(done) / \(appState.workflowItems.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    ForEach(appState.workflowItems) { item in
                        workflowChip(item)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(appState.workflowItems) { item in
                        workflowChip(item, fullWidth: true)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .fill(LauncherTheme.cardBackground)
                .shadow(color: .black.opacity(0.04), radius: 6, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(LauncherTheme.cardBorder, lineWidth: 1)
        )
    }

    private func workflowChip(_ item: LaunchWorkflowItem, fullWidth: Bool = false) -> some View {
        HStack(spacing: 6) {
            workflowIcon(for: item.state)

            VStack(alignment: .leading, spacing: 0) {
                Text(item.title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(item.state == .pending ? .secondary : .primary)
                    .lineLimit(1)
                if let detail = item.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if fullWidth { Spacer(minLength: 0) }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: fullWidth ? .infinity : nil, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(item.state == .pending ? Color.primary.opacity(0.03) : Color.primary.opacity(0.055))
        )
    }

    // MARK: Log panel

    private var logPanel: some View {
        VStack(spacing: 0) {
            logHeader

            if isLogPanelExpanded {
                Divider()
                    .opacity(0.35)

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(appState.logLines.enumerated()), id: \.offset) { entry in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("❯")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Color(red: 0.40, green: 0.64, blue: 0.90).opacity(0.85))
                                    Text(entry.element)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(logColor(for: entry.element))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .id(entry.offset)
                            }
                        }
                        .padding(12)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150, maxHeight: 240)
                    .onChange(of: appState.logLines.count) { count in
                        guard count > 0 else { return }
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(count - 1, anchor: .bottom)
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.55))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(LauncherTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.04), radius: 6, x: 0, y: 2)
        .animation(.easeInOut(duration: 0.22), value: isLogPanelExpanded)
    }

    private var logHeader: some View {
        HStack(spacing: 9) {
            Image(systemName: "terminal")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)

            Text("运行日志")
                .font(.system(size: 12.5, weight: .semibold))

            Text("\(appState.logLines.count)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.06), in: Capsule())

            Spacer()

            Button {
                let allLogs = appState.logLines.joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(allLogs, forType: .string)
                justCopiedLogs = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    justCopiedLogs = false
                }
            } label: {
                ButtonLabel(
                    icon: justCopiedLogs ? "checkmark" : "doc.on.doc",
                    text: justCopiedLogs ? "已复制" : "复制"
                )
            }
            .buttonStyle(ModernActionButtonStyle(variant: .secondary, compact: true))
            .help("复制所有运行日志")

            Button {
                showClearLogsConfirm = true
            } label: {
                ButtonLabel(icon: "trash", text: "清理")
            }
            .buttonStyle(ModernActionButtonStyle(variant: .secondary, compact: true))
            .help("清空修复日志与系统日志")
            .confirmationDialog(
                "确认清理日志",
                isPresented: $showClearLogsConfirm,
                titleVisibility: .visible
            ) {
                Button("确认清理", role: .destructive) {
                    appState.clearLogs()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除修复日志和运行日志文件，此操作不可恢复。")
            }

            Button {
                isLogPanelExpanded.toggle()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isLogPanelExpanded ? 180 : 0))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isLogPanelExpanded ? "收起日志" : "展开日志")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(LauncherTheme.cardBackground)
    }

    private func logColor(for line: String) -> Color {
        let upper = line.uppercased()
        if upper.contains("[ERROR]") || upper.contains("FAILED") || upper.contains("ERROR:") {
            return Color(red: 0.91, green: 0.49, blue: 0.50)
        } else if upper.contains("[WARN]") || upper.contains("WARNING:") {
            return Color(red: 0.94, green: 0.80, blue: 0.56)
        } else if upper.contains("[DEBUG]") {
            return Color(red: 0.55, green: 0.59, blue: 0.67)
        } else if upper.contains("SUCCESS") || upper.contains("[INFO]") {
            return Color(red: 0.44, green: 0.75, blue: 0.56)
        }
        return Color.primary.opacity(0.82)
    }

    // MARK: Actions

    private var cleanEnvironmentButton: some View {
        Button {
            showCleanEnvironmentConfirm = true
        } label: {
            ButtonLabel(icon: "trash", text: "清理环境")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(ModernActionButtonStyle(variant: .secondary))
        .disabled(appState.isRunningWorkflow)
        .confirmationDialog(
            "确认清理环境",
            isPresented: $showCleanEnvironmentConfirm,
            titleVisibility: .visible
        ) {
            Button("确认清理", role: .destructive) {
                appState.cleanEnvironment()
            }
            Button("取消", role: .cancel) {}
        } message: {
            if appState.selectedApp.targetType == .cliBinary {
                Text("将删除当前 \(appState.selectedApp.displayName) 的修复目录及符号链接，并还原原始二进制文件（如有备份）。")
            } else {
                Text("将删除当前 \(appState.selectedApp.displayName) 的解锁版应用及相关配置文件。")
            }
        }
    }

    /// 当前目标是否需要「修复」才能接上网关（判据见 ProxyDeliveryMode）。
    private var needsPatch: Bool {
        // 版本必须从「当前选中目标」的包里现读，不能借 appInfo ——
        // 切换目标的那一帧里 appInfo 还是上一个应用的版本，拿它判定会让
        // <2.39 的目标（IDE 2.10）瞬间满足注入条件，冒出「修复应用」再消失。
        ProxyDeliveryMode.requiresDylibInjection(
            app: appState.selectedApp,
            version: ProxyDeliveryMode.installedVersion(of: FileSystemPaths.targetApp)
        )
    }

    /// appInfo 是否已经描述「当前选中的目标」。
    ///
    /// 切换目标时 appInfo 是异步刷新的，这一帧里它仍属于上一个应用：
    /// 此时任何基于它的判断（版本、bundle id、路径）都会指向错误的对象，
    /// 结果就是操作区先渲染一遍旧状态的按钮再跳变。宁可显示「读取中」。
    private var isAppInfoCurrent: Bool {
        guard let info = appState.appInfo else { return false }
        switch appState.selectedApp.targetType {
        case .appBundle:
            return info.bundleIdentifier == appState.selectedApp.bundleIdentifier
        case .cliBinary:
            return true
        }
    }

    /// 不同目标「为什么不需要修复」的原因不一样，说错了比不说更误导。
    private var repairNotNeededExplanation: String {
        let version = appState.appInfo?.version ?? "未知"
        switch appState.selectedApp {
        case .antigravityIDE:
            return "IDE 的模型请求走 Electron 网络栈，不读环境变量；启动时会把 http.proxy 写进 IDE 的 settings.json（只影响该 IDE，不动系统代理），因此不需要 dylib 注入。版本 \(version) 已实机验证。"
        default:
            return "当前版本 \(version) 的模型请求直接读环境变量代理，点「启动应用」即可接入网关；dylib 注入只对 Gemini、CLI 工具和 2.39 以下的旧版本需要。"
        }
    }

    /// 不需要修复时替代按钮位置的说明：解释「为什么这里没有修复按钮」，
    /// 而不是让用户以为功能丢了。
    private var repairNotNeededHint: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("此版本无需修复", systemImage: "checkmark.seal.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
            Text(repairNotNeededExplanation)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.green.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.green.opacity(0.18), lineWidth: 1)
        )
    }

    private func patchedAppButton(label: String, disabled: Bool) -> some View {
        Button {
            appState.patchOnly()
        } label: {
            ButtonLabel(icon: "wrench", text: label)
                .frame(maxWidth: .infinity)
        }
        .primaryActionStyle()
        .disabled(disabled)
    }

    private func revealInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @ViewBuilder
    private func workflowIcon(for state: LaunchWorkflowStepState) -> some View {
        switch state {
        case .pending:
            Image(systemName: "circle.dashed")
                .font(.system(size: 11))
                .foregroundStyle(.gray.opacity(0.5))
        case .running:
            RotatingIcon()
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
        }
    }
}

// MARK: - Hero meta row

private struct HeroMetaRow: View {
    let label: String
    let value: String
    var mono: Bool = false
    var secondary: Bool = false
    var action: (() -> Void)? = nil

    @State private var isHovered = false
    @State private var justCopied = false

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .leading)

            Text(value)
                .font(.system(size: 11.5, design: mono ? .monospaced : .default))
                .foregroundStyle(secondary ? Color.secondary : Color.primary.opacity(0.88))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(value)

            if isHovered, !value.isEmpty, !value.hasPrefix("(") {
                HStack(spacing: 2) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                        justCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            justCopied = false
                        }
                    } label: {
                        Image(systemName: justCopied ? "checkmark" : "doc.on.doc")
                    }
                    .iconButtonStyle()
                    .help(justCopied ? "已复制" : "复制")

                    if let action {
                        Button(action: action) {
                            Image(systemName: "arrow.right.to.line.compact")
                        }
                        .iconButtonStyle()
                        .help("在 Finder 中定位")
                    }
                }
                .transition(.opacity)
            }

            Spacer(minLength: 0)
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }
}

private struct RotatingIcon: View {
    @State private var degree = 0.0
    var body: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: 11))
            .foregroundStyle(.blue)
            .rotationEffect(.degrees(degree))
            .onAppear {
                withAnimation(.linear(duration: 1.5).repeatForever(autoreverses: false)) {
                    degree = 360.0
                }
            }
    }
}

// MARK: - Proxy Status Info

private struct ProxyStatusInfo: View {
    @EnvironmentObject private var appState: LauncherAppState
    @Binding var proxyConnected: Bool

    @State private var lastResult: ProxyProbeResult?
    @State private var isChecking = false
    private let service = ProxyConnectivityService()

    private var proxyOK: Bool { lastResult?.isOK == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Circle()
                    .fill(lastResult == nil ? Color.secondary.opacity(0.5) : (proxyOK ? Color.green : Color.red))
                    .frame(width: 6.5, height: 6.5)

                Text(lastResult == nil ? "未检测" : (proxyOK ? "已连接" : "连接异常"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(lastResult == nil ? .secondary : (proxyOK ? Color.green : Color.red))

                Spacer(minLength: 4)

                Button {
                    check()
                } label: {
                    ButtonLabel(
                        icon: isChecking ? "hourglass" : "antenna.radiowaves.left.and.right",
                        text: isChecking ? "检测中" : "检测"
                    )
                }
                .buttonStyle(ModernActionButtonStyle(variant: .secondary, compact: true))
                .disabled(isChecking)
            }

            Text("\(appState.proxyConfigDraft.proxy.host):\(appState.proxyConfigDraft.proxy.port)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let result = lastResult, !result.isOK, let error = result.error {
                Text(error)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .onAppear { check() }
    }

    private func check() {
        guard !isChecking else { return }
        let cfg = appState.proxyConfigDraft.proxy
        isChecking = true
        DispatchQueue.global(qos: .userInitiated).async {
            let r = service.probe(host: cfg.host, port: cfg.port, type: cfg.type)
            DispatchQueue.main.async {
                lastResult = r
                proxyConnected = r.isOK
                isChecking = false
            }
        }
    }
}

private struct MitmToggleRow: View {
    @EnvironmentObject private var appState: LauncherAppState

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Circle()
                    .fill((appState.proxyConfigDraft.mitm?.modelRoutingEnabled ?? false) ? Color.purple : Color.secondary.opacity(0.5))
                    .frame(width: 6.5, height: 6.5)

                Text((appState.proxyConfigDraft.mitm?.modelRoutingEnabled ?? false) ? "已开启" : "未开启")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.85))

                Spacer(minLength: 4)

                Toggle("", isOn: Binding(
                    get: { appState.proxyConfigDraft.mitm?.modelRoutingEnabled ?? false },
                    set: { newValue in
                        if appState.proxyConfigDraft.mitm != nil {
                            appState.proxyConfigDraft.mitm?.modelRoutingEnabled = newValue
                        } else {
                            appState.proxyConfigDraft.mitm = .init(modelRoutingEnabled: newValue)
                        }
                        appState.saveProxyConfig()
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help("切换后会自动重启本地网关并生效")
            }

            Text("将 AI 接口请求重定向至本地转译代理，切换后自动重启网关生效")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
    }
}
