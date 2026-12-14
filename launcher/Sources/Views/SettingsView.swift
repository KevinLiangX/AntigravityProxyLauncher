import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: LauncherAppState
    @State private var revealGithubToken = false
    /// 手动重启网关的进行状态与结果。以前点完只写日志，界面上毫无反馈。
    @State private var isRestartingGateway = false
    @State private var gatewayRestartFeedback: String?
    @State private var gatewayRestartFailed = false
    private let proxyManager = ProxyManager.shared

    /// 缓存的网关状态。不能直接用 ProxyManager.gatewayState：它内部同步 spawn
    /// launchctl，放在 body 里会让每次重绘都跑好几个子进程。
    @State private var gatewayState: ProxyManager.GatewayState = .stopped

    private func refreshGatewayState() {
        proxyManager.gatewayStateAsync { gatewayState = $0 }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LauncherTheme.sectionSpacing) {
                LauncherPageHeader(
                    icon: "gearshape.fill",
                    iconColor: .gray,
                    title: "偏好设置",
                    subtitle: "网关、模型映射与更新等本地设置。"
                )

                appearanceCard
                gatewayCard
                updateCard
                footerCard

                Spacer(minLength: 0)
            }
            .padding(LauncherTheme.pagePadding)
        }
        .background(LauncherTheme.canvasBackground)
        .onAppear {
            appState.loadSettings()
            refreshGatewayState()
        }
    }

    private var rowDivider: some View {
        Divider().opacity(0.4)
    }

    // MARK: - 外观

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionCardHeader(
                icon: "dock.rectangle",
                iconColor: .teal,
                title: "外观",
                subtitle: "窗口与 Dock 呈现方式"
            )

            VStack(spacing: 0) {
                FormRow(
                    title: "隐藏 Dock 图标",
                    subtitle: "隐藏后需重启应用生效，应用仅显示在菜单栏中。"
                ) {
                    Toggle("", isOn: $appState.settingsDraft.hideDockIcon)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
            }
            .padding(.horizontal, 12)
            .background(innerSurface)
        }
        .cardStyle()
    }

    // MARK: - 本地网关

    private var gatewayCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionCardHeader(
                icon: "network.badge.shield.half.filled",
                iconColor: .indigo,
                title: "本地网关 (18081)",
                subtitle: "Antigravity / IDE 中由 Go 写成的组件都经由此网关代理"
            ) {
                StatusDotBadge(
                    text: gatewayState.isRunning ? "运行中" : "未运行",
                    color: gatewayState.isRunning ? .green : .secondary,
                    pulsing: gatewayState.isRunning
                )
            }

            VStack(spacing: 0) {
                FormRow(title: "当前托管方式", subtitle: gatewayState.label) {
                    Button {
                        restartGateway()
                    } label: {
                        if isRestartingGateway {
                            HStack(spacing: 6) {
                                ProgressView().scaleEffect(0.55).frame(width: 12, height: 12)
                                Text("重启中…")
                            }
                        } else {
                            ButtonLabel(icon: "arrow.triangle.2.circlepath", text: "重启网关")
                        }
                    }
                    .buttonStyle(ModernActionButtonStyle(variant: .secondary, compact: true))
                    .disabled(isRestartingGateway)
                }

                rowDivider

                FormRow(
                    title: "退出后保留网关",
                    subtitle: appState.settingsDraft.keepGatewayAlive
                        ? "网关交给 launchd 常驻，退出 Launcher / 崩溃 / 重启都不影响，可继续给本机其它工具提供 127.0.0.1:18081 的模型服务。"
                        : "网关随 Launcher 一起停止，不占用后台；LaunchAgent 配置保留，下次打开 Launcher 会自动拉起。"
                ) {
                    Toggle("", isOn: $appState.settingsDraft.keepGatewayAlive)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
            }
            .padding(.horizontal, 12)
            .background(innerSurface)

            if let feedback = gatewayRestartFeedback {
                InlineBannerView(
                    style: gatewayRestartFailed ? .danger : .success,
                    message: feedback
                )
                .transition(.opacity)
            }

            Text("网关是应用的组成部分，随 Launcher 安装与启动；这里只提供手动重启（改了上游代理等设置后想立即生效时可点）。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    appState.loadSettings()
                } label: {
                    ButtonLabel(icon: "arrow.counterclockwise", text: "恢复默认")
                }
                .secondaryActionStyle()

                Button {
                    appState.saveSettings()
                    // RunAtLoad / KeepAlive 只在 bootstrap 时读取，改完要重载网关
                    ProxyManager.shared.applyGatewayPolicy()
                } label: {
                    ButtonLabel(icon: "square.and.arrow.down", text: "保存并应用")
                }
                .primaryActionStyle()

                Spacer()
            }
        }
        .cardStyle()
        .animation(.easeInOut(duration: 0.2), value: gatewayRestartFeedback)
    }

    // MARK: - 更新

    private var updateCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionCardHeader(
                icon: "arrow.down.circle",
                iconColor: .purple,
                title: "Launcher 更新提醒",
                subtitle: "当前版本 \(appState.launcherVersionText)"
            ) {
                if let info = appState.releaseUpdateInfo,
                   info.isUpdateAvailable,
                   !appState.isReleaseVersionIgnored(info.latestVersion) {
                    StatusDotBadge(text: "有新版 \(info.latestVersion)", color: .orange)
                }
            }

            VStack(spacing: 0) {
                FormRow(title: "更新来源", subtitle: nil) {
                    TextField("GitHub 仓库地址，如 OpsinTech/AntigravityProxyLauncher", text: $appState.settingsDraft.releaseFeedURL)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .multilineTextAlignment(.trailing)
                        .frame(width: 340)
                }

                rowDivider

                FormRow(title: "授信域名", subtitle: "仅自建 feed 时需要，逗号分隔") {
                    TextField("可选", text: $appState.settingsDraft.releaseFeedTrustedHosts)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .frame(width: 340)
                }

                rowDivider

                FormRow(title: "GitHub Token", subtitle: "配置后 API 限额从 60 次/小时提升至 5000 次/小时") {
                    HStack(spacing: 6) {
                        Group {
                            if revealGithubToken {
                                TextField("可选", text: $appState.settingsDraft.githubToken)
                            } else {
                                SecureField("可选", text: $appState.settingsDraft.githubToken)
                            }
                        }
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.trailing)

                        Button {
                            revealGithubToken.toggle()
                        } label: {
                            ButtonLabel(
                                icon: revealGithubToken ? "eye.slash" : "eye",
                                text: revealGithubToken ? "隐藏" : "显示"
                            )
                        }
                        .buttonStyle(ModernActionButtonStyle(variant: .secondary, compact: true))
                    }
                    .frame(width: 340)
                }
            }
            .padding(.horizontal, 12)
            .background(innerSurface)

            HStack(spacing: 10) {
                Button {
                    appState.checkLauncherUpdates(manual: true)
                } label: {
                    ButtonLabel(icon: "arrow.down.circle", text: "检查更新")
                }
                .primaryActionStyle()

                Button {
                    appState.checkLauncherUpdates(manual: true, forceRefresh: true)
                } label: {
                    ButtonLabel(icon: "arrow.clockwise", text: "强制刷新")
                }
                .secondaryActionStyle()
                .help("清除缓存并重新检查")

                if !appState.settingsDraft.releaseIgnoredVersion.isEmpty {
                    Text("已忽略版本: \(appState.settingsDraft.releaseIgnoredVersion)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)

                    Button {
                        appState.clearIgnoredReleaseVersion()
                    } label: {
                        ButtonLabel(icon: "bell", text: "恢复提醒")
                    }
                    .secondaryActionStyle()
                }

                Spacer()
            }

            if let status = appState.releaseUpdateStatusMessage, !status.isEmpty {
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            if let error = appState.releaseUpdateErrorMessage, !error.isEmpty {
                InlineBannerView(style: .danger, message: error)
            }

            Text("Token 仅用于检查更新，权限范围只需 public_repo（或无权限亦可）。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .cardStyle()
    }

    // MARK: - Footer

    private var footerCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("运行时用户层环境变量路径: \(FileSystemPaths.settingsFile.path)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Spacer(minLength: 8)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(FileSystemPaths.settingsFile.path, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .iconButtonStyle()
            .help("复制路径")
        }
        .cardStyle(padding: 12)
    }

    // MARK: - Helpers

    private var innerSurface: some View {
        RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
            .fill(LauncherTheme.insetBackground)
            .overlay(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .strokeBorder(LauncherTheme.subtleBorder, lineWidth: 1)
            )
    }

    /// 手动重启网关，并把结果同时显示在行内和全局提示里。
    private func restartGateway() {
        guard !isRestartingGateway else { return }
        isRestartingGateway = true
        gatewayRestartFeedback = nil
        gatewayRestartFailed = false
        appState.showToast("正在重启本地网关…", kind: .info, duration: 3)

        proxyManager.restartGatewayManually { outcome in
            isRestartingGateway = false
            switch outcome {
            case .healthy:
                gatewayRestartFeedback = "网关已重启，18081 端口健康检查通过"
                gatewayRestartFailed = false
                appState.showToast("网关已重启，健康检查通过", kind: .success)
            case .unhealthy:
                gatewayRestartFeedback = "网关未在预期时间内监听 18081，请查看诊断页日志"
                gatewayRestartFailed = true
                appState.showToast("网关重启失败：18081 无响应", kind: .failure)
            case .alreadyStarting:
                gatewayRestartFeedback = "网关正在启动中，请稍后再试"
                gatewayRestartFailed = true
                appState.showToast("网关正在启动中，请稍后再试", kind: .info)
            }
            // 结果出来后再刷新一次状态点，避免显示旧值。
            refreshGatewayState()
        }
    }

}
