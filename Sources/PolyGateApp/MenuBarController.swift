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

    /// 绑定应用模型。
    init(model: AppModel) {
        self.model = model
        super.init()
    }

    /// 安装状态项、订阅模型变化并刷新标题。
    func install() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(
                systemSymbolName: "point.3.connected.trianglepath.dotted",
                accessibilityDescription: "PolyGate"
            )
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeading
            button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            button.target = self
            button.action = #selector(togglePanel(_:))
        }
        statusItem = item
        observeModel()
    }

    /// 展示或收起居中的拓扑面板。
    @objc private func togglePanel(_ sender: Any?) {
        if let panel, panel.isVisible {
            hidePanel()
            return
        }
        showPanel()
    }

    /// 构建并居中展示拓扑面板：以菜单栏状态项为水平锚点居中，顶部贴近菜单栏下沿。
    private func showPanel() {
        let panel = panel ?? makePanel()
        position(panel)
        panel.makeKeyAndOrderFront(nil)
    }

    /// 将面板定位到当前菜单栏状态项正下方；状态项宽度随标题变化时重新对齐。
    private func position(_ panel: NSPanel) {
        let screen = statusItem?.button?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let width = Self.panelWidth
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

    /// 收起拓扑面板并释放焦点。
    private func hidePanel() {
        panel?.orderOut(nil)
    }

    /// 创建无边框浮动面板并挂载 SwiftUI 拓扑视图。
    private func makePanel() -> MenuBarPanel {
        let hosting = NSHostingController(
            rootView: MenuBarTopologyPanel(model: model) { [weak self] in
                self?.presentMainWindow()
            }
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
        hostingController = hosting
        self.panel = panel
        return panel
    }

    /// 将主窗口置前并激活应用；面板失去焦点后自动收起。
    private func presentMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        let mainWindow = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" })
            ?? NSApp.windows.first(where: { $0.title == "PolyGate" })
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// 用 Observation 追踪模型读取，在路由或调用变化时重新刷新菜单栏标题。
    private func observeModel() {
        withObservationTracking {
            refreshStatusItemTitle()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeModel()
            }
        }
    }

    /// 刷新菜单栏标题为当前主路由链；无调用时只保留应用图标，并同步已打开面板的位置。
    private func refreshStatusItemTitle() {
        statusItem?.button?.title = model.menuBarTopologyText ?? ""
        if let panel, panel.isVisible {
            position(panel)
        }
    }

    /// 面板失去键盘焦点时收起，避免遮挡主窗口。
    func windowDidResignKey(_ notification: Notification) {
        hidePanel()
    }

    /// 面板固定宽度（点）。
    private static let panelWidth: CGFloat = 460
    /// 面板顶部相对菜单栏下沿的间距。
    private static let topGap: CGFloat = 6
    /// 面板与屏幕左右边缘的最小安全间距。
    private static let edgeMargin: CGFloat = 12
}

/// 可成为 key 的无边框面板，用于承载居中拓扑视图并接收按钮点击；样式无标题栏与关闭按钮。
private final class MenuBarPanel: NSPanel {
    /// 允许无边框面板接收键盘与按钮交互。
    override var canBecomeKey: Bool { true }
    /// 拓扑面板不作为主窗口。
    override var canBecomeMain: Bool { false }
}
