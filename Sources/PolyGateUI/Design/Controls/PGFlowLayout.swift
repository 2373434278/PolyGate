import SwiftUI

/// 自动换行的标签流：用于标签、能力徽标与详情元数据，按可用宽度贪心换行。
struct PGFlowLayout: Layout {
    /// 相邻子视图的水平间距与相邻行之间的垂直间距；默认 5。
    var spacing: CGFloat = 5
    @Environment(\.layoutDirection) private var layoutDirection

    /// 单次布局内缓存的子视图测量结果，避免 `sizeThatFits` 与 `placeSubviews` 重复测量。
    struct Cache {
        var sizes: [CGSize] = []
    }

    /// 一次换行计算的结果：每个子视图相对布局原点的位置与整体尺寸。
    private struct ComputedLayout {
        var positions: [CGPoint]
        var size: CGSize
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(sizes: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    }

    /// 按建议宽度贪心换行布局，返回所有子视图包裹后的总尺寸（宽度受限于建议宽度，高度为所有行高之和）。
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let sizes = resolvedSizes(subviews: subviews, cache: &cache)
        return computeLayout(sizes: sizes, maxWidth: proposal.width ?? .infinity).size
    }

    /// 在给定边界内按行依次放置子视图，超出右边界时换行并累计行高；从右到左布局方向下按镜像位置摆放。
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let sizes = resolvedSizes(subviews: subviews, cache: &cache)
        let layout = computeLayout(sizes: sizes, maxWidth: bounds.width)
        for (index, subview) in subviews.enumerated() {
            let xOffset: CGFloat
            if layoutDirection == .rightToLeft {
                xOffset = bounds.maxX - layout.positions[index].x - sizes[index].width
            } else {
                xOffset = bounds.minX + layout.positions[index].x
            }
            let origin = CGPoint(
                x: xOffset,
                y: bounds.minY + layout.positions[index].y
            )
            subview.place(at: origin, proposal: ProposedViewSize(sizes[index]))
        }
    }

    /// 取缓存尺寸；子视图数量变化（缓存尚未更新）时即时测量并回填缓存。
    private func resolvedSizes(subviews: Subviews, cache: inout Cache) -> [CGSize] {
        if cache.sizes.count != subviews.count {
            cache.sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        }
        return cache.sizes
    }

    /// 测量与摆放共用的换行规则：贪心逐项累加，超出 `maxWidth` 时换行并累计行高。
    private func computeLayout(sizes: [CGSize], maxWidth: CGFloat) -> ComputedLayout {
        var positions: [CGPoint] = []
        positions.reserveCapacity(sizes.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for size in sizes {
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            widest = max(widest, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        let clampedWidth = maxWidth.isFinite ? min(widest, max(0, maxWidth)) : widest
        return ComputedLayout(
            positions: positions,
            size: CGSize(width: clampedWidth, height: y + rowHeight)
        )
    }
}
