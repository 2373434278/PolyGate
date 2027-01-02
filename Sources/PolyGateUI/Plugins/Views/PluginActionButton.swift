import SwiftUI

/// 插件市场操作按钮：统一主/次/危险样式与禁用态。
struct PluginActionButton: View {
    /// 按钮文案。
    let title: String
    /// 按钮语义。
    let role: Role
    /// 是否禁用。
    let isDisabled: Bool
    /// 点击回调。
    let action: () -> Void

    /// 按钮语义。
    enum Role {
        case primary, secondary, danger
    }

    /// 创建操作按钮。
    init(title: String, role: Role = .secondary, isDisabled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.role = role
        self.isDisabled = isDisabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(foreground)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(background))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(border, lineWidth: role == .secondary ? 1 : 0)
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
    }

    private var foreground: Color {
        switch role {
        case .primary: return Color.white
        case .secondary: return PGTheme.ink
        case .danger: return PGTheme.danger
        }
    }

    private var background: Color {
        switch role {
        case .primary: return PGTheme.accent
        case .secondary: return PGTheme.surface
        case .danger: return PGTheme.dangerSoft
        }
    }

    private var border: Color {
        role == .secondary ? PGTheme.border : Color.clear
    }
}
