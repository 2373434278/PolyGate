import Foundation
import SwiftUI

// MARK: - Supporting views / layout

/// 画布背景点阵，间距 16pt，不参与命中测试。
struct TopoDotGrid: View {
    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 16
            var dots = Path()
            var y: CGFloat = 8
            while y < size.height {
                var x: CGFloat = 8
                while x < size.width {
                    dots.addEllipse(in: CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
                    x += spacing
                }
                y += spacing
            }
            context.fill(dots, with: .color(PGTheme.topoGridDot))
        }
        .allowsHitTesting(false)
    }
}

/// 将节点在 "topoCanvas" 命名坐标系中的 frame 写入偏好值。
struct TopoNodeFrameReader: View {
    /// 写入偏好字典的节点键（caller:/hub/agent:）。
    let nodeKey: String

    var body: some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: TopoNodeFramePreferenceKey.self,
                value: [nodeKey: geo.frame(in: .named("topoCanvas"))]
            )
        }
    }
}

/// 聚合各节点 frame 的偏好键，重复键以新值覆盖。
struct TopoNodeFramePreferenceKey: PreferenceKey {
    /// 无节点时的空字典。
    static let defaultValue: [String: CGRect] = [:]

    /// 合并子视图上报的 frame，同一节点键以新值覆盖旧值。
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 简单流式布局：按最大宽度换行排列子视图，行内垂直居中，行间使用固定间距。
struct TopoFlowLayout: Layout {
    /// 单行允许的最大宽度。
    var maxWidth: CGFloat
    /// 同行子视图之间的水平间距。
    var horizontalSpacing: CGFloat = 4
    /// 行与行之间的垂直间距。
    var verticalSpacing: CGFloat = 4

    /// 布局过程中单行的子视图索引、总宽度与最大高度。
    private struct Row {
        /// 该行子视图在 subviews 中的索引。
        var indices: [Int] = []
        /// 与 `indices` 一一对应的子视图测量尺寸，供 placeSubviews 复用避免二次测量。
        var sizes: [CGSize] = []
        /// 该行累计宽度（含水平间距）。
        var width: CGFloat = 0
        /// 该行最高子视图高度。
        var height: CGFloat = 0
    }

    /// 将提案/边界宽度规范化为布局换行上限；非正宽度按 `maxWidth` 兜底。
    private func clampedLimit(_ width: CGFloat?) -> CGFloat {
        guard let width, width > 0 else { return maxWidth }
        return min(maxWidth, width)
    }

    /// 按 maxWidth 贪心换行并测量每行尺寸，返回行列表与整体尺寸。
    private func measure(subviews: Subviews, limit: CGFloat) -> (rows: [Row], size: CGSize) {
        var rows: [Row] = []
        var current = Row()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let addedWidth = current.indices.isEmpty ? size.width : horizontalSpacing + size.width
            if !current.indices.isEmpty, current.width + addedWidth > limit {
                rows.append(current)
                current = Row(indices: [index], sizes: [size], width: size.width, height: size.height)
            } else {
                current.indices.append(index)
                current.sizes.append(size)
                current.width += addedWidth
                current.height = max(current.height, size.height)
            }
        }
        if !current.indices.isEmpty {
            rows.append(current)
        }
        let width = min(rows.map(\.width).max() ?? 0, limit)
        let height = rows.reduce(0) { $0 + $1.height } + CGFloat(max(rows.count - 1, 0)) * verticalSpacing
        return (rows, CGSize(width: width, height: height))
    }

    /// 返回流式布局测量得到的整体尺寸。
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        measure(subviews: subviews, limit: clampedLimit(proposal.width)).size
    }

    /// 在 bounds 内逐行放置子视图，每个子视图在所在行内垂直居中。
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let measured = measure(subviews: subviews, limit: clampedLimit(bounds.width))
        var y = bounds.minY
        for row in measured.rows {
            var x = bounds.minX
            for (offset, index) in row.indices.enumerated() {
                let size = row.sizes[offset]
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                    proposal: ProposedViewSize(size)
                )
                x += size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }
}
