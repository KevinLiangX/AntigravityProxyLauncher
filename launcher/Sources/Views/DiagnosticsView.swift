import SwiftUI

// MARK: - Data model

private enum FileReferenceSection: CaseIterable {
    case logs
    case configs

    var title: String {
        switch self {
        case .logs: return "日志文件"
        case .configs: return "配置文件"
        }
    }

    var subtitle: String {
        switch self {
        case .logs: return "运行期日志，排查异常时优先查看 Go 代理日志"
        case .configs: return "所有持久化配置，可直接编辑后重启生效"
        }
    }

    var iconName: String {
        switch self {
        case .logs: return "doc.text.magnifyingglass"
        case .configs: return "gearshape.2"
        }
    }

    var tint: Color {
        switch self {
        case .logs: return .orange
        case .configs: return .purple
        }
    }
}

private struct FileReferenceEntry: Identifiable {
    let id = UUID()
    let label: String
    let path: String
    let iconName: String
    let section: FileReferenceSection
    let usesDirectoryForReveal: Bool
}

// MARK: - Path builder

private func buildFileEntries() -> [FileReferenceEntry] {
    let home = FileManager.default.homeDirectoryForCurrentUser

    // ── 日志文件（全局） ──
    var entries: [FileReferenceEntry] = [
        FileReferenceEntry(
            label: "运行时配置目录",
            path: home.appendingPathComponent(".config/antigravity").path,
            iconName: "folder",
            section: .logs,
            usesDirectoryForReveal: true
        ),
        FileReferenceEntry(
            label: "Go 代理日志",
            path: home.appendingPathComponent(".config/antigravity/mitm_proxy.log").path,
            iconName: "terminal",
            section: .logs,
            usesDirectoryForReveal: false
        ),
        FileReferenceEntry(
            label: "Wrapper 生成日志",
            path: FileSystemPaths.patchLogFile.path,
            iconName: "wrench.and.screwdriver",
            section: .logs,
            usesDirectoryForReveal: false
        ),

    ]

    // ── 配置文件（全局） ──
    entries.append(FileReferenceEntry(
        label: "偏好设置",
        path: FileSystemPaths.settingsFile.path,
        iconName: "gearshape",
        section: .configs,
        usesDirectoryForReveal: false
    ))
    entries.append(FileReferenceEntry(
        label: "模型映射配置",
        path: FileSystemPaths.userModelRoutingConfigFile.path,
        iconName: "arrow.triangle.branch",
        section: .configs,
        usesDirectoryForReveal: false
    ))
    entries.append(FileReferenceEntry(
        label: "MITM CA 证书",
        path: home.appendingPathComponent(".config/antigravity/goproxy_ca.pem").path,
        iconName: "lock.shield",
        section: .configs,
        usesDirectoryForReveal: false
    ))

    // ── 配置文件（全局代理配置） ──
    entries.append(FileReferenceEntry(
        label: "合并信任库（系统根 + 网关 CA）",
        path: FileSystemPaths.combinedCAFile.path,
        iconName: "checkmark.shield",
        section: .configs,
        usesDirectoryForReveal: false
    ))
    entries.append(FileReferenceEntry(
        label: "CLI wrapper",
        path: FileSystemPaths.patchedCLIWrapper.path,
        iconName: "terminal",
        section: .configs,
        usesDirectoryForReveal: false
    ))
    entries.append(FileReferenceEntry(
        label: "代理配置",
        path: FileSystemPaths.userProxyConfigFile.path,
        iconName: "slider.horizontal.3",
        section: .configs,
        usesDirectoryForReveal: false
    ))

    return entries
}

// MARK: - Main view

struct DiagnosticsView: View {
    @EnvironmentObject private var appState: LauncherAppState
    @State private var entries: [FileReferenceEntry] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LauncherTheme.sectionSpacing) {
                LauncherPageHeader(
                    icon: "stethoscope",
                    iconColor: .teal,
                    title: "系统诊断",
                    subtitle: "查看平台所有日志与配置文件的存储路径，便于问题排查与手动定位。",
                    trailing: {
                        Button {
                            appState.refresh()
                        } label: {
                            ButtonLabel(icon: "arrow.clockwise", text: "刷新")
                        }
                        .secondaryActionStyle()
                    }
                )

                // 证书信任库状态（比"去翻日志"直观得多）
                if let ca = appState.caBundleStatus {
                    CABundleStatusCard(status: ca)
                }

                // Section cards
                ForEach(FileReferenceSection.allCases, id: \.self) { section in
                    let sectionEntries = entries.filter { $0.section == section }
                    FileReferenceSectionCard(section: section, entries: sectionEntries)
                }

                Spacer()
            }
            .padding(LauncherTheme.pagePadding)
        }
        .background(LauncherTheme.canvasBackground)
        .onAppear {
            entries = buildFileEntries()
            // 用户可能直接从侧栏进来而没经过首页，这里补一次刷新，
            // 保证证书卡片不会显示成上一轮的旧状态。
            appState.refresh()
        }
    }
}

// MARK: - 证书信任库状态卡片

/// 展示 `combined_ca.pem` 的真实状态。
///
/// 这类问题的历史表现非常绕：用户看到的是 `oauth2.googleapis.com/token` 的
/// `x509: certificate signed by unknown authority`，但根因是「信任库不完整 +
/// 旧补丁包把路径写死进了 Info.plist」。把张数、来源、注入方式摊在诊断页上，
/// 以后不需要再让用户去翻 Launcher 日志里的 `source=… count=…`。
private struct CABundleStatusCard: View {
    let status: CABundleStatus

    private var tint: Color {
        switch status.severity {
        case .ok: return .green
        case .missing, .notInjected, .injectionMissing: return .orange
        }
    }

    private var iconName: String {
        switch status.severity {
        case .ok: return "checkmark.shield.fill"
        case .missing: return "shield.slash"
        case .notInjected, .injectionMissing: return "exclamationmark.triangle.fill"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(tint.opacity(0.14))
                    Image(systemName: iconName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(tint)
                }
                .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text("证书信任库")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("system roots + goproxy CA → combined_ca.pem")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                StatusDotBadge(text: status.summary, color: tint)
            }

            VStack(spacing: 0) {
                detailRow("证书张数", "\(status.certCount) / 门槛 \(status.threshold)", mono: true)
                rowDivider
                detailRow("生成来源", status.sourceDescription)
                rowDivider
                detailRow("生成时间", status.generatedAt.map { Self.timeFormatter.string(from: $0) } ?? "未知（旧版本生成）")
                rowDivider
                detailRow("注入方式", status.injectionDescription)
                rowDivider
                detailRow("文件路径", status.path, mono: true, selectable: true)
            }
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .fill(LauncherTheme.insetBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .strokeBorder(LauncherTheme.subtleBorder, lineWidth: 1)
            )

            if case .injectionMissing = status.severity {
                InlineBannerView(
                    style: .danger,
                    message: "处理建议：先退出目标应用，点一次「生成 wrapper」，再启动。"
                )
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .fill(LauncherTheme.cardBackground)
                .shadow(color: .black.opacity(0.045), radius: 8, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(tint.opacity(0.26), lineWidth: 1)
        )
    }

    private var rowDivider: some View {
        Divider().opacity(0.35)
    }

    private func detailRow(_ label: String, _ value: String, mono: Bool = false, selectable: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .leading)
            Group {
                if selectable {
                    Text(value).textSelection(.enabled)
                } else {
                    Text(value)
                }
            }
            .font(.system(size: 11.5, design: mono ? .monospaced : .default))
            .foregroundStyle(.primary.opacity(0.88))
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Section card

private struct FileReferenceSectionCard: View {
    let section: FileReferenceSection
    let entries: [FileReferenceEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionCardHeader(
                icon: section.iconName,
                iconColor: section.tint,
                title: section.title,
                subtitle: section.subtitle
            ) {
                Text("\(entries.count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
            }

            VStack(spacing: 0) {
                ForEach(entries) { entry in
                    FileReferenceRow(entry: entry)
                    if entry.id != entries.last?.id {
                        Divider()
                            .opacity(0.35)
                            .padding(.leading, 32)
                    }
                }
            }
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .fill(LauncherTheme.insetBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: LauncherTheme.innerCornerRadius, style: .continuous)
                    .strokeBorder(LauncherTheme.subtleBorder, lineWidth: 1)
            )
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .fill(LauncherTheme.cardBackground)
                .shadow(color: .black.opacity(0.045), radius: 8, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: LauncherTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(LauncherTheme.cardBorder, lineWidth: 1)
        )
    }
}

// MARK: - Row

private struct FileReferenceRow: View {
    let entry: FileReferenceEntry

    @State private var isHovered = false
    @State private var justCopied = false

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(isHovered ? 0.075 : 0.045))
                Image(systemName: entry.iconName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(entry.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.path)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 8)

            if isHovered {
                HStack(spacing: 2) {
                    Button(action: copyPath) {
                        Image(systemName: justCopied ? "checkmark" : "doc.on.doc")
                    }
                    .iconButtonStyle()
                    .help(justCopied ? "已复制" : "复制路径")

                    Button(action: revealInFinder) {
                        Image(systemName: "arrow.right.to.line.compact")
                    }
                    .iconButtonStyle()
                    .help("在 Finder 中显示")
                }
                .transition(.opacity)
            }
        }
        .padding(.vertical, 7)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }

    private func copyPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.path, forType: .string)
        justCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            justCopied = false
        }
    }

    private func revealInFinder() {
        let url = URL(fileURLWithPath: entry.path)
        if entry.usesDirectoryForReveal {
            NSWorkspace.shared.open(url)
        } else {
            let parentDir = url.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parentDir.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                NSWorkspace.shared.open(parentDir)
            }
        }
    }
}
