import SwiftUI
import AppKit
import Darwin

@main
struct AntigravityProxyLauncherApp: App {
    @StateObject private var appState = LauncherAppState()
    @StateObject private var authViewModel = AuthViewModel()

    init() {
        do {
            try FileSystemPaths.ensureRuntimeDirectoriesExist()
        } catch {
            LauncherLogger.warn("Failed to ensure runtime directories: \(error.localizedDescription)")
        }

        switch LauncherCLICommandParser.parse(from: CommandLine.arguments) {
        case .doctor:
            Darwin.exit(LauncherDoctor().run())
        case .verifyPatched:
            Darwin.exit(LauncherDoctor().verifyPatchedAppFromCLI())
        case .verifyAll:
            Darwin.exit(LauncherDoctor().verifyAllTargetsFromCLI())
        case .restartGateway:
            Darwin.exit(LauncherDoctor().restartGatewayFromCLI())
        case .patchAndLaunch:
            Darwin.exit(LauncherDoctor().patchAndLaunchFromCLI())
        case .help:
            print(LauncherCLICommandParser.helpText)
            Darwin.exit(0)
        case .unknown(let arg):
            print("未知参数: \(arg)")
            print(LauncherCLICommandParser.helpText)
            Darwin.exit(2)
        case .none:
            let bundleIdentifier = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if bundleIdentifier.isEmpty {
#if DEBUG
                print("当前进程缺少主 Bundle Identifier，已切换为开发模式继续启动 GUI。")
                LauncherLogger.warn("Missing bundle identifier in DEBUG run. Continue GUI bootstrap for local development.")
#else
                print("当前进程缺少主 Bundle Identifier，已跳过 GUI 启动。")
                print("请使用 .app 方式启动 GUI，或改用 CLI 诊断命令。")
                print(LauncherCLICommandParser.helpText)
                Darwin.exit(2)
#endif
            } else {
                LauncherLogger.info("GUI bootstrap with bundle identifier: \(bundleIdentifier)")
            }

            let hideDock = AntigravityProxyLauncherApp.loadHideDockIconSetting()
            if hideDock {
                NSApplication.shared.setActivationPolicy(.accessory)
                NSApplication.shared.activate(ignoringOtherApps: true)
                LauncherLogger.info("Dock icon hidden (setting from file)")
            } else {
                NSApplication.shared.setActivationPolicy(.regular)
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
            break
        }

        LauncherLogger.info("Launcher started in GUI mode. If no terminal output appears, check the app window in Dock/桌面。")
        ProxyManager.shared.startProxy()
    }

    var body: some Scene {
        WindowGroup {
            HomeView()
                .overlay(alignment: .bottom) {
                    LauncherToastOverlay()
                        .environmentObject(appState)
                }
                .environmentObject(appState)
                .environmentObject(authViewModel)
                .frame(minWidth: 900, minHeight: 600)
                .sheet(isPresented: Binding(
                    get: { !appState.isActivated },
                    set: { _ in }
                )) {
                    ActivationView()
                        .environmentObject(appState)
                        .interactiveDismissDisabled(true)
                }
        }

        MenuBarExtra {
            menuBarContent
                .environmentObject(appState)
                .environmentObject(authViewModel)
        } label: {
            menuBarIcon
        }
    }

    /// 菜单栏里只列「装了的 / 打过补丁的 / 正在跑的」目标。
    /// 以前会把没装的也列出来并置灰（如 Codex），菜单一半是死行，纯噪音。
    private var visibleMenuBarApps: [TargetApp] {
        TargetApp.allCases.filter { app in
            guard let status = appState.allAppStatuses[app] else { return false }
            return status.isInstalled || status.isPatched || status.isRunning
        }
    }

    @ViewBuilder
    private var menuBarContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            if visibleMenuBarApps.isEmpty {
                Text("未检测到已安装的目标应用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            }

            ForEach(visibleMenuBarApps) { app in
                let status = appState.allAppStatuses[app]
                    ?? MenuBarAppStatus(app: app, isInstalled: false, isRunning: false, isPatched: false,
                                        needsPatch: ProxyDeliveryMode.requiresDylibInjection(app: app))

                Menu {
                    if status.isRunning {
                        Button {
                            appState.stopSpecificApp(app)
                        } label: {
                            Label("关闭", systemImage: "stop.circle")
                        }
                    }
                    if status.isPatched && !status.isRunning {
                        Button {
                            appState.launchSpecificApp(app)
                        } label: {
                            Label("启动", systemImage: "play.circle")
                        }
                    }
                    if status.isInstalled {
                        Button {
                            appState.patchSpecificApp(app)
                        } label: {
                            Label("修复", systemImage: "wrench")
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: app.iconName)
                            .frame(width: 18)
                        Text(app.displayName)
                        Spacer(minLength: 12)
                        Text(status.statusText)
                            .font(.caption)
                            .foregroundStyle(colorForStatus(status))
                    }
                }
            }

            Divider()

            Button("显示主窗口") {
                NSApplication.shared.activate(ignoringOtherApps: true)
                if let window = NSApplication.shared.windows.first(where: { $0.title.contains("Antigravity") }) {
                    window.makeKeyAndOrderFront(nil)
                }
            }

            Button("退出 Launcher") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(minWidth: 220)
        // 菜单每次展开都重算一次：否则刚装/刚删的目标要等主窗口刷新才出现
        .onAppear { appState.refreshAllAppStatuses() }
    }

    private func colorForStatus(_ status: MenuBarAppStatus) -> Color {
        if status.isRunning { return .green }
        if status.isPatched { return .yellow }
        if status.isInstalled { return .secondary }
        return .gray
    }

    private var menuBarIcon: some View {
        let icon = menuBarResizedIcon()
        return Image(nsImage: icon)
    }

    private func menuBarResizedIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        if let appIcon = NSApp.applicationIconImage,
           let rep = NSBitmapImageRep(
               bitmapDataPlanes: nil,
               pixelsWide: Int(size.width),
               pixelsHigh: Int(size.height),
               bitsPerSample: 8,
               samplesPerPixel: 4,
               hasAlpha: true,
               isPlanar: false,
               colorSpaceName: .deviceRGB,
               bytesPerRow: 0,
               bitsPerPixel: 32
           ) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            appIcon.draw(in: NSRect(origin: .zero, size: size),
                         from: .zero,
                         operation: .copy,
                         fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            let resized = NSImage(size: size)
            resized.addRepresentation(rep)
            return resized
        }
        return NSImage(systemSymbolName: "shippingbox.fill", accessibilityDescription: nil) ?? NSImage()
    }

    private static func loadHideDockIconSetting() -> Bool {
        let fileURL = FileSystemPaths.settingsFile
        guard let data = try? Data(contentsOf: fileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (json["hideDockIcon"] as? Bool) ?? false
    }
}
