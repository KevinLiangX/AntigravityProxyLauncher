import SwiftUI

struct ProxySettingsView: View {
    @EnvironmentObject private var appState: LauncherAppState

    @State private var isChecking = false
    @State private var connectivityResult: ProxyProbeResult?
    @State private var fileExists = false
    @State private var hasUnsavedChanges = false
    @State private var baseline: ProxyConfig = .default
    private let connectivityService = ProxyConnectivityService()

    private var portText: Binding<String> {
        Binding(
            get: { String(appState.proxyConfigDraft.proxy.port) },
            set: { input in
                let digits = input.filter { $0.isNumber }
                guard !digits.isEmpty else { return }
                if let value = Int(digits) {
                    appState.proxyConfigDraft.proxy.port = min(max(value, 1), 65535)
                }
            }
        )
    }

    /// 模型映射总开关:切换即写入 proxy_config.json(与首页行为一致)
    private var modelRoutingToggleBinding: Binding<Bool> {
        Binding(
            get: { appState.proxyConfigDraft.mitm?.modelRoutingEnabled ?? false },
            set: { newValue in
                if appState.proxyConfigDraft.mitm != nil {
                    appState.proxyConfigDraft.mitm?.modelRoutingEnabled = newValue
                } else {
                    appState.proxyConfigDraft.mitm = .init(modelRoutingEnabled: newValue)
                }
                appState.saveProxyConfig()
                syncBaseline()
            }
        )
    }

    private var proxyTypeBinding: Binding<String> {
        Binding(
            get: {
                let raw = appState.proxyConfigDraft.proxy.type.lowercased()
                if raw.contains("http") { return "http" }
                if raw.contains("socks") { return "socks5" }
                return raw.isEmpty ? "socks5" : raw
            },
            set: { appState.proxyConfigDraft.proxy.type = $0 }
        )
    }

    private var isHTTPType: Bool {
        appState.proxyConfigDraft.proxy.type.lowercased().contains("http")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LauncherTheme.sectionSpacing) {
                LauncherPageHeader(
                    icon: "slider.horizontal.3",
                    iconColor: .accentColor,
                    title: "代理设置",
                    subtitle: "配置上游 SOCKS5 / HTTP 代理节点，所有目标应用共享此配置。",
                    trailing: {
                        HStack(spacing: 8) {
                            StatusDotBadge(
                                text: connectivityText,
                                color: connectivityDotColor,
                                pulsing: isChecking
                            )
                            detectButton
                        }
                    }
                )

                endpointCard

                featureCard

                fileCard

                if appState.configStatusMessage != nil || appState.configErrorMessage != nil {
                    statusBanners
                }

                saveBar
                    .cardStyle(padding: 14)

                Spacer(minLength: 0)
            }
            .padding(LauncherTheme.pagePadding)
        }
        .background(LauncherTheme.canvasBackground)
        .onAppear {
            appState.loadProxyConfigIfNeeded()
            syncBaseline()
            refreshFileState()
            checkConnectivity()
        }
        .onChange(of: appState.proxyConfigDraft) { newValue in
            refreshFileState()
            hasUnsavedChanges = (newValue != baseline)
        }
    }

    // MARK: - Endpoint card

    private var endpointCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionCardHeader(
                icon: "network",
                iconColor: .blue,
                title: "上游节点",
                subtitle: "本地代理客户端（Clash / Mihomo / V2RayN 等）的监听地址"
            ) {
                Text(isHTTPType ? "HTTP 代理" : "SOCKS5 代理")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }

            VStack(spacing: 0) {
                FormRow(title: "协议类型", subtitle: "决定 SOCKS5 握手方式（HTTP 类型会走 CONNECT）") {
                    Picker("", selection: proxyTypeBinding) {
                        Text("SOCKS5").tag("socks5")
                        Text("HTTP").tag("http")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 168)
                }

                rowDivider

                FormRow(title: "主机地址", subtitle: "代理客户端所在主机，本机填 127.0.0.1") {
                    TextField("127.0.0.1", text: $appState.proxyConfigDraft.proxy.host)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .frame(width: 168)
                }

                rowDivider

                FormRow(title: "端口", subtitle: "Clash 默认 7890 / 7891，V2RayN 默认 10808 / 10809") {
                    TextField("7897", text: portText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .frame(width: 168)
                }
            }
            .padding(.horizontal, 14)
            .background(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .fill(LauncherTheme.insetBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .strokeBorder(LauncherTheme.subtleBorder, lineWidth: 1)
            )

            if let result = connectivityResult, !result.isOK, let error = result.error {
                InlineBannerView(style: .danger, message: "连接失败：\(error)")
            }
        }
        .cardStyle()
    }

    // MARK: - Features card

    private var featureCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            SectionCardHeader(
                icon: "cpu",
                iconColor: .purple,
                title: "功能与行为",
                subtitle: "日志详细程度、模型映射开关，以及仅为老版本目标保留的 FakeIP 参数"
            )

            VStack(spacing: 0) {
                FormRow(title: "日志级别", subtitle: "debug 会记录每次隧道与转译细节，排查问题时使用") {
                    Picker("", selection: $appState.proxyConfigDraft.logLevel) {
                        Text("error").tag("error")
                        Text("warn").tag("warn")
                        Text("info").tag("info")
                        Text("debug").tag("debug")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                }

                rowDivider

                FormRow(title: "模型映射", subtitle: "把 AI 接口请求重定向到本地转译代理，切换立即生效") {
                    Toggle("", isOn: modelRoutingToggleBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .help("切换后会自动重启本地网关并生效")
                }

                rowDivider

                FormRow(title: "FakeIP 隧道", subtitle: "仅 Antigravity < 2.39 与 Gemini 需要；≥ 2.39 改用 LSEnvironment 环境变量注入，不需要 FakeIP") {
                    Toggle("", isOn: $appState.proxyConfigDraft.fakeIP.enabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }

                if appState.proxyConfigDraft.fakeIP.enabled {
                    rowDivider

                    FormRow(title: "FakeIP 网段", subtitle: "CIDR 形式；Clash 的 fake-ip 段默认也是 198.18.0.0/15，两边重叠会互相抢流量") {
                        TextField("198.18.0.0/15", text: $appState.proxyConfigDraft.fakeIP.cidr)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .multilineTextAlignment(.trailing)
                            .frame(width: 168)
                    }
                }
            }
            .padding(.horizontal, 14)
            .background(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .fill(LauncherTheme.insetBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .strokeBorder(LauncherTheme.subtleBorder, lineWidth: 1)
            )
        }
        .cardStyle()
    }

    // MARK: - File card

    private var fileCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionCardHeader(
                icon: "doc.text",
                iconColor: .secondary,
                title: "配置文件",
                subtitle: "保存后会立即重写该文件，并按新配置重启本地网关"
            ) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(fileExists ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(fileExists ? "已就绪" : "尚未生成")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(fileExists ? Color.green : Color.orange)
                }
            }

            HStack(spacing: 8) {
                Text(FileSystemPaths.userProxyConfigFile.path)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Spacer(minLength: 8)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(FileSystemPaths.userProxyConfigFile.path, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .iconButtonStyle()
                .help("复制路径")

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([FileSystemPaths.userProxyConfigFile])
                } label: {
                    Image(systemName: "arrow.right.to.line.compact")
                }
                .iconButtonStyle()
                .help("在 Finder 中显示")
            }
            .innerPanelStyle(padding: 10)
        }
        .cardStyle()
    }

    // MARK: - Status banners

    private var statusBanners: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let msg = appState.configStatusMessage {
                InlineBannerView(style: .success, message: msg)
            }
            if let err = appState.configErrorMessage {
                InlineBannerView(style: .danger, message: err)
            }
        }
    }

    // MARK: - Save bar

    private var rowDivider: some View {
        Divider()
            .opacity(0.4)
            .padding(.leading, 2)
    }

    // MARK: - Buttons

    private var detectButton: some View {
        Button {
            checkConnectivity()
        } label: {
            ButtonLabel(
                icon: isChecking ? "hourglass" : "antenna.radiowaves.left.and.right",
                text: isChecking ? "检测中" : "检测"
            )
        }
        .buttonStyle(ModernActionButtonStyle(variant: .secondary))
        .disabled(isChecking)
    }

    private var saveBar: some View {
        HStack(spacing: 10) {
            Button {
                appState.loadProxyConfig()
                syncBaseline()
                hasUnsavedChanges = false
            } label: {
                ButtonLabel(icon: "arrow.counterclockwise", text: "恢复已保存")
            }
            .secondaryActionStyle()

            Button {
                appState.saveProxyConfig()
                syncBaseline()
                hasUnsavedChanges = false
            } label: {
                ButtonLabel(icon: "square.and.arrow.down", text: "保存并应用")
            }
            .primaryActionStyle()
            .disabled(!hasUnsavedChanges && appState.configErrorMessage == nil)

            if hasUnsavedChanges {
                Text("有未保存的修改")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .transition(.opacity)
            }

            Spacer()
        }
        .animation(.easeInOut(duration: 0.18), value: hasUnsavedChanges)
    }

    // MARK: - Connectivity

    private var connectivityDotColor: Color {
        guard let r = connectivityResult else { return .secondary }
        return r.isOK ? .green : .red
    }

    private var connectivityText: String {
        guard let r = connectivityResult else { return "未检测" }
        return r.isOK ? "已连接" : "连接异常"
    }

    private func checkConnectivity() {
        guard !isChecking else { return }
        let cfg = appState.proxyConfigDraft.proxy
        isChecking = true
        DispatchQueue.global(qos: .userInitiated).async {
            let r = connectivityService.probe(host: cfg.host, port: cfg.port, type: cfg.type)
            DispatchQueue.main.async {
                connectivityResult = r
                isChecking = false
            }
        }
    }

    private func refreshFileState() {
        fileExists = FileManager.default.fileExists(atPath: FileSystemPaths.userProxyConfigFile.path)
    }

    private func syncBaseline() {
        baseline = appState.proxyConfigDraft
        hasUnsavedChanges = false
    }
}

// MARK: - Reusable form row

/// 设置页统一的行：左侧标题 + 说明，右侧控件。
struct FormRow<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: () -> Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 12)

            content()
        }
        .padding(.vertical, 10)
    }
}
