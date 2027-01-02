import AppKit
import PolyGateUI
import SwiftUI

/// 应用代理：负责启动激活、首次窗口尺寸迁移、关闭窗口不退出、Dock 重开恢复窗口，
/// 以及退出前异步等待网关与调用协调器收尾。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// SwiftUI 通过 `@NSApplicationDelegateAdaptor` 自行实例化代理；这里用静态存储保证
    /// `AppContainer` 设置的收尾闭包能被真正接收 `applicationWillTerminate` 的实例读取。
    private static var shutdownHandler: (@Sendable () async -> Void)?
    /// 启动完成后的外观应用回调；此时 NSApp 已就绪。
    private static var appearanceHandler: (@MainActor () -> Void)?
    /// 启动完成后安装 macOS 菜单栏图标与拓扑面板的回调。
    private static var menuBarHandler: (@MainActor () -> Void)?
    /// 主窗口被关闭后重新打开它的回调，由 SwiftUI 的 `openWindow` 动作注册。
    private static var reopenMainWindowHandler: (@MainActor () -> Void)?
    /// 主场景标识与标题；窗口查找始终优先使用标识。
    static let mainWindowID = "main"
    static let mainWindowTitle = "PolyGate"
    /// 退出收尾是否已在进行：阻止退出挂起期间的重复请求再次执行收尾或重复回复系统。
    private static var isTerminating = false

    /// 注册退出收尾闭包，由 `AppContainer` 在安装运行时后覆盖设置；旧运行时的闭包会被替换。
    /// 闭包在 `applicationShouldTerminate` 中被异步等待，应完成网关停止与调用排空。
    static func setShutdownHandler(_ handler: @escaping @Sendable () async -> Void) {
        shutdownHandler = handler
    }

    /// 注册启动后的外观回调，由 `AppContainer` 绑定当前 `AppModel`。
    static func setAppearanceHandler(_ handler: @escaping @MainActor () -> Void) {
        appearanceHandler = handler
    }

    /// 注册启动后的菜单栏安装回调，由 `AppContainer` 提供菜单栏控制器。
    static func setMenuBarHandler(_ handler: @escaping @MainActor () -> Void) {
        menuBarHandler = handler
    }

    /// 注册由 SwiftUI `openWindow` 支撑的主窗口重开回调。
    static func setReopenMainWindowHandler(_ handler: @escaping @MainActor () -> Void) {
        reopenMainWindowHandler = handler
    }

    /// 将主窗口置前并激活应用；主窗口已关闭时通过已注册的 SwiftUI 动作重建，而不是依赖可能不存在的标题。
    static func presentMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow = NSApp.windows.first(where: { $0.identifier?.rawValue == mainWindowID }) {
            mainWindow.makeKeyAndOrderFront(nil)
            return
        }
        if let reopenMainWindowHandler {
            reopenMainWindowHandler()
        }
    }

    /// 启动完成后将应用置为常规前台应用并激活，随后尽力完成一次性的窗口尺寸迁移。
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        Self.appearanceHandler?()
        Self.menuBarHandler?()
        applyInitialWindowSizeIfNeeded()
    }

    /// 首次启动（含从旧版本升级）把过大的恢复窗口收敛到舒适尺寸并居中；后续启动尊重用户手动调整。
    private func applyInitialWindowSizeIfNeeded(attempts: Int = 0) {
        let key = "PolyGate.initialWindowFrameApplied"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let mainWindow = NSApp.windows.first(where: { $0.identifier?.rawValue == Self.mainWindowID })
            ?? NSApp.windows.first(where: { $0.title == Self.mainWindowTitle })
            ?? NSApp.windows.first(where: {
                $0.isVisible && $0.level == .normal && $0.contentView != nil
            })
        guard let window = mainWindow else {
            guard attempts < 25 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                MainActor.assumeIsolated {
                    self?.applyInitialWindowSizeIfNeeded(attempts: attempts + 1)
                }
            }
            return
        }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxWidth = max(1040, min(1120, visible.width - 120))
        let maxHeight = max(680, min(720, visible.height - 100))
        let width = min(window.frame.width, maxWidth)
        let height = min(window.frame.height, maxHeight)
        let frame = NSRect(
            x: visible.midX - width / 2,
            y: visible.midY - height / 2,
            width: width,
            height: height
        )
        window.setFrame(frame, display: true)
        let autosaveName = window.frameAutosaveName.isEmpty ? "main" : window.frameAutosaveName
        window.saveFrame(usingName: autosaveName)
        // 仅在真正设置并持久化后写入标记，避免一次未生效就永久跳过迁移。
        UserDefaults.standard.set(true, forKey: key)
    }

    /// 关闭最后一个窗口不退出应用，保持网关与正在进行的调用继续运行。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 关闭窗口不停止网关、不退出 App；只有退出 App 才停止监听并取消调用。
        false
    }

    /// 无可见窗口时用户点击 Dock 图标重新显示主窗口；总是允许系统处理重开事件。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Self.presentMainWindow()
        }
        return true
    }

    /// 若已注册收尾闭包，则延迟退出（`.terminateLater`），在后台 Task 中等待闭包完成后再回复
    /// 系统允许终止；未注册时立即退出。等待期间系统处于退出挂起状态。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.isTerminating { return .terminateLater }
        guard let handler = Self.shutdownHandler else { return .terminateNow }
        Self.isTerminating = true
        Task { @MainActor in
            await handler()
            Self.isTerminating = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// SwiftUI 应用入口：持有应用代理与 `AppContainer`，创建主窗口并将 `AppModel` 交给
/// `RootView`；同时移除系统默认的「新建」命令。
@main
struct PolyGateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var container: AppContainer

    /// 创建容器（触发异步 bootstrap）并绑定为主窗口状态，窗口首次出现时即可访问 `appModel`。
    init() {
        _container = State(initialValue: AppContainer())
    }

    var body: some Scene {
        Window(AppDelegate.mainWindowTitle, id: AppDelegate.mainWindowID) {
            RootView(model: container.appModel)
                .frame(minWidth: 1040, minHeight: 680)
                .background(MainWindowReopenRegistrar())
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

/// 隐藏注册器：把 SwiftUI 的 `openWindow` 动作交给 `AppDelegate`，使主窗口关闭后仍可通过菜单栏或 Dock 重开。
@MainActor
private struct MainWindowReopenRegistrar: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                AppDelegate.setReopenMainWindowHandler {
                    openWindow(id: AppDelegate.mainWindowID)
                }
            }
    }
}
