import AppKit
import Observation
import PolyGateUI
import SwiftUI

/// 管理 macOS 系统菜单栏图标与居中显示的路由拓扑面板。
@MainActor
final class MenuBarController: NSObject, NSWindowDelegate {
    /// 驱动菜单栏摘要与面板内容的应用模型。
    private let model: AppModel
    /// 系统菜单栏状态项；应用生命周期内保持同一实例。
    private var statusItem: NSStatusItem?
    /// 居中的无边框拓扑面板。
    private var panel: MenuBarPanel?
    /// 面板承载的 SwiftUI 拓扑内容控制器。
    private var hostingController: NSHostingController<MenuBarTopologyPanel>?
    /// 悬停打开面板的延时任务。
    private var hoverOpenTask: Task<Void, Never>?
    /// 悬停离开面板后的延时关闭任务。
    private var hoverCloseTask: Task<Void, Never>?
    /// 面板内容是否处于悬停状态。
    private var isPanelHovered = false
    /// 非 key 悬停面板首次点击的本地事件监听，确保点击行时先取得键盘焦点。
    private var localClickMonitor: Any?
    /// 上次写入状态项按钮的无障碍标签，避免无关模型变化触发重复布局。
    private var lastAccessibilityLabel: String?
    /// 是否已排入一次主线程重定位，合并连续刷新请求。
    private var pendingRelayout = false

    /// 绑定应用模型。
    init(model: AppModel) {
        self.model = model
        super.init()
    }

    /// 安装状态项、订阅模型变化并刷新无障碍标签。
    func install() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(
                systemSymbolName: "point.3.connected.trianglepath.dotted",
                accessibilityDescription: "PolyGate"
            )
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageOnly
            button.title = ""
            button.target = self
            button.action = #selector(togglePanel(_:))
            button.addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                    owner: self,
                    userInfo: nil
                )
            )
        }
        statusItem = item
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        observeModel()
    }

    /// 应用失去激活状态时收起面板；覆盖不会收到 resign key 的非 key 悬停预览面板。
    @objc private func applicationDidResignActive(_ notification: Notification) {
        hidePanel()
    }

    /// 展示或收起居中的拓扑面板。
    @objc private func togglePanel(_ sender: Any?) {
        hoverOpenTask?.cancel()
        if let panel, panel.isVisible {
            if panel.isKeyWindow {
                hidePanel()
            } else {
                panel.makeKeyAndOrderFront(nil)
                position(panel)
            }
            return
        }
        showPanel(interactive: true)
    }

    /// 悬停在菜单栏状态项上时延时展示拓扑面板；点击时同步关闭。
    @objc(mouseEntered:) private func handleMouseEntered(_ event: NSEvent) {
        if event.window === panel {
            panelHoverChanged(true)
            return
        }
        guard event.window === statusItem?.button?.window else { return }
        hoverCloseTask?.cancel()
        guard panel?.isVisible != true else { return }
        hoverOpenTask?.cancel()
        hoverOpenTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hoverOpenDelay)
            guard let self, !Task.isCancelled else { return }
            guard self.panel?.isVisible != true else { return }
            self.showPanel(interactive: false)
        }
    }

    /// 鼠标离开菜单栏状态项或面板时，延时收起悬停预览面板。
    @objc(mouseExited:) private func handleMouseExited(_ event: NSEvent) {
        if event.window === panel {
            panelHoverChanged(false)
            return
        }
        guard event.window === statusItem?.button?.window else { return }
        hoverOpenTask?.cancel()
        guard let panel, panel.isVisible, !panel.isKeyWindow, !isPanelHovered else { return }
        scheduleHoverClose()
    }

    /// 同步 SwiftUI 浮层的悬停状态，并在离开非 key 面板后延时关闭。
    private func panelHoverChanged(_ hovering: Bool) {
        isPanelHovered = hovering
        if hovering {
            hoverOpenTask?.cancel()
            hoverCloseTask?.cancel()
        } else if let panel, panel.isVisible, !panel.isKeyWindow {
            scheduleHoverClose()
        }
    }

    /// 延时关闭非 key 的悬停预览面板；期间鼠标回到菜单栏状态项或面板会取消关闭。
    private func scheduleHoverClose() {
        hoverCloseTask?.cancel()
        hoverCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hoverCloseDelay)
            guard let self, !Task.isCancelled else { return }
            guard let panel = self.panel, panel.isVisible, !panel.isKeyWindow, !self.isPanelHovered else {
                return
            }
            self.hidePanel()
        }
    }

    /// 构建并居中展示拓扑面板：以菜单栏状态项为水平锚点居中，顶部贴近菜单栏下沿。
    /// `interactive` 为 false 时用于悬停预览，不主动抢占键盘焦点。
    private func showPanel(interactive: Bool) {
        hoverOpenTask?.cancel()
        hoverCloseTask?.cancel()
        let panel = panel ?? makePanel()
        position(panel)
        if interactive {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    /// 将面板定位到当前菜单栏状态项正下方；状态项宽度随标题变化时重新对齐。
    private func position(_ panel: NSPanel) {
        let screen = statusItem?.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let width = MenuBarTopologyPanel.panelWidth
        panel.contentView?.layoutSubtreeIfNeeded()
        let contentHeight = panel.contentView?.fittingSize.height ?? 0
        let height = max(contentHeight, 1)
        let visible = screen.visibleFrame
        let anchorX = statusAnchorX(in: screen) ?? visible.midX
        let minX = visible.minX + Self.edgeMargin
        let maxX = visible.maxX - width - Self.edgeMargin
        let x = min(max(anchorX - width / 2, minX), max(maxX, minX))
        let frame = NSRect(
            x: x,
            y: visible.maxY - height - Self.topGap,
            width: width,
            height: height
        )
        panel.setFrame(frame, display: true)
    }

    /// 返回菜单栏状态项按钮在屏幕坐标中的水平中心；布局完成前为 nil。
    private func statusAnchorX(in screen: NSScreen) -> CGFloat? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        let rectInWindow = button.convert(button.bounds, to: nil)
        let rectInScreen = window.convertToScreen(rectInWindow)
        guard screen.frame.intersects(rectInScreen) else { return nil }
        return rectInScreen.midX
    }

    /// 收起拓扑面板并释放焦点并取消悬停相关延时任务。
    private func hidePanel() {
        hoverOpenTask?.cancel()
        hoverCloseTask?.cancel()
        isPanelHovered = false
        panel?.orderOut(nil)
    }

    /// 创建无边框浮动面板并挂载 SwiftUI 拓扑视图。
    private func makePanel() -> MenuBarPanel {
        let hosting = NSHostingController(
            rootView: MenuBarTopologyPanel(
                model: model,
                onOpenMainWindow: { [weak self] in
                    self?.presentMainWindow()
                },
                onHoverChanged: { [weak self] hovering in
                    self?.panelHoverChanged(hovering)
                }
            )
        )
        hosting.sizingOptions = [.preferredContentSize]
        let panel = MenuBarPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentViewController = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        if let contentView = panel.contentView {
            contentView.addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                    owner: self,
                    userInfo: nil
                )
            )
        }
        installLocalEventMonitor()
        hostingController = hosting
        self.panel = panel
        return panel
    }

    /// 本地面板事件监听：面板内首次点击先取得键盘焦点，Escape 关闭可见面板。
    private func installLocalEventMonitor() {
        guard localClickMonitor == nil else { return }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else {
                return event
            }
            if event.type == .keyDown {
                guard panel.isKeyWindow, event.keyCode == Self.escapeKeyCode else { return event }
                self.hidePanel()
                return nil
            }
            guard !panel.isKeyWindow, panel.frame.contains(NSEvent.mouseLocation) else {
                return event
            }
            panel.makeKey()
            return event
        }
    }

    /// 将主窗口置前并激活应用；主窗口已关闭时交给 SwiftUI 重新打开。
    private func presentMainWindow() {
        AppDelegate.presentMainWindow()
    }

    /// 用 Observation 追踪模型读取，在路由或调用变化时刷新状态项的无障碍标签。
    private func observeModel() {
        withObservationTracking {
            _ = PGI18n.state.language
            refreshStatusItemPresentation()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeModel()
            }
        }
    }

    /// 状态项只显示图标；主路由链写入无障碍标签，并同步已打开面板的位置与高度。
    private func refreshStatusItemPresentation() {
        let label = model.menuBarTopologyText ?? "PolyGate"
        if lastAccessibilityLabel != label {
            lastAccessibilityLabel = label
            statusItem?.button?.setAccessibilityLabel(label)
        }
        guard let panel, panel.isVisible, !pendingRelayout else { return }
        pendingRelayout = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingRelayout = false
            guard let panel = self.panel, panel.isVisible else { return }
            panel.contentView?.layoutSubtreeIfNeeded()
            self.position(panel)
        }
    }

    /// 面板失去键盘焦点时收起，避免遮挡主窗口。
    func windowDidResignKey(_ notification: Notification) {
        hidePanel()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        MainActor.assumeIsolated {
            hoverOpenTask?.cancel()
            hoverCloseTask?.cancel()
            if let localClickMonitor {
                NSEvent.removeMonitor(localClickMonitor)
            }
        }
    }

    /// 面板顶部相对菜单栏下沿的间距。
    private static let topGap: CGFloat = 6
    /// 面板与屏幕左右边缘的最小安全间距。
    private static let edgeMargin: CGFloat = 12
    /// 悬停菜单栏状态项后打开预览的防抖延迟。
    private static let hoverOpenDelay: Duration = .milliseconds(120)
    /// 鼠标离开菜单栏状态项或面板后收起预览的延迟。
    private static let hoverCloseDelay: Duration = .milliseconds(220)
    /// Escape 键码。
    private static let escapeKeyCode: UInt16 = 53
}

/// 可成为 key 的无边框面板，用于承载居中拓扑视图并接收按钮点击；样式无标题栏与关闭按钮。
private final class MenuBarPanel: NSPanel {
    /// 允许无边框面板接收键盘与按钮交互。
    override var canBecomeKey: Bool { true }
    /// 拓扑面板不作为主窗口。
    override var canBecomeMain: Bool { false }
}
