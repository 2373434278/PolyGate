import SwiftUI
import PolyGateCore
import PolyGateDomain

/// Library「插件市场」分类内容：运行时前提、市场刷新、插件卡片网格与详情表单。
struct PluginMarketView: View {
    /// 运行时界面控制器。
    @Bindable var controller: PluginRuntimeController
    /// 当前搜索文本（由 LibraryStore 注入）。
    let query: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedPlugin: PluginManifest?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            runtimeNotice
            marketHeader
            if controller.isMarketplaceStale {
                Text(PGI18n.source("plugin_market_cached"))
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.waiting)
            }
            if let error = controller.marketplaceErrorText {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.danger)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = controller.pluginStateErrorText {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(PGTheme.danger)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if plugins.isEmpty {
                emptyState
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                    ForEach(plugins) { manifest in
                        PluginCardView(controller: controller, manifest: manifest) {
                            selectedPlugin = manifest
                        }
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
                    }
                }
                .animation(reduceMotion ? nil : PGMotion.standard, value: plugins.map(\.id))
            }
        }
        .sheet(item: $selectedPlugin) { manifest in
            PluginDetailSheet(
                controller: controller,
                manifest: controller.marketplacePlugins.first(where: { $0.id == manifest.id }) ?? manifest
            )
        }
    }

    private var plugins: [PluginManifest] {
        let all = controller.marketplacePlugins
        let tokens = LibraryCatalog.tokens(for: query)
        guard !tokens.isEmpty else { return all }
        return all.filter { manifest in
            let haystack = ([manifest.id, manifest.name, manifest.summary] + manifest.tags)
                .joined(separator: " ")
                .lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }
    }

    private var runtimeNotice: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: controller.isRuntimeReadyForPlugins ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(controller.isRuntimeReadyForPlugins ? PGTheme.success : PGTheme.waiting)
            VStack(alignment: .leading, spacing: 2) {
                Text(PGI18n.source("plugin_runtime_requirement_title"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(controller.statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PGTheme.muted)
            }
            Spacer(minLength: 0)
            if !controller.isRuntimeReadyForPlugins {
                PluginActionButton(
                    title: isRuntimeBroken ? PGI18n.source("runtime_repair") : PGI18n.source("runtime_install"),
                    role: .primary,
                    isDisabled: !controller.canInstall
                ) {
                    Task { await controller.install() }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PGTheme.neutralSoft)
        )
    }

    private var isRuntimeBroken: Bool {
        if case .broken = controller.runtimeStatus { return true }
        return false
    }

    private var marketHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(PGI18n.source("plugin_market_title"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(PGTheme.ink)
                Text(marketMetaText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PGTheme.muted)
            }
            Spacer(minLength: 0)
            if controller.isRefreshingCatalog {
                ProgressView().controlSize(.mini)
            }
            PluginActionButton(
                title: PGI18n.source("plugin_market_refresh"),
                isDisabled: controller.isBusy || controller.isRefreshingCatalog
            ) {
                Task { await controller.refreshCatalog() }
            }
        }
    }

    private var marketMetaText: String {
        let total = controller.marketplacePlugins.count
        let count = plugins.count
        let countText = count == total
            ? PGI18n.pick("\(total) 个插件", "\(total) plugins")
            : PGI18n.pick("\(count)/\(total) 个插件", "\(count) of \(total) plugins")
        if let verifiedAt = controller.marketplaceVerifiedAt {
            return countText + PGI18n.pick(
                " · 索引验签于 \(verifiedAt.formatted(date: .omitted, time: .shortened))",
                " · index verified at \(verifiedAt.formatted(date: .omitted, time: .shortened))"
            )
        }
        return countText + PGI18n.pick(" · 内置离线清单", " · built-in offline catalog")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(PGI18n.source("plugin_market_empty_title"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(PGTheme.ink)
            Text(PGI18n.source("plugin_market_empty_desc"))
                .font(.system(size: 11.5))
                .foregroundStyle(PGTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(PGTheme.neutralSoft)
        )
    }
}
