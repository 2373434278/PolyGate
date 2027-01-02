import Foundation
import Observation
import os
import PolyGateDomain

/// 界面显示语言（对应原型 `polygate-prototype-language`）。
public enum PGLanguage: String, CaseIterable, Sendable, Identifiable {
    /// 简体中文（默认界面语言）。
    case zhCN = "zh-CN"
    /// 英文。
    case en = "en"

    /// `Identifiable` 标识，直接使用 `rawValue`。
    public var id: String { rawValue }

    /// 界面语言选项的中文显示名称（“简体中文”/“English”）。
    public var label: String {
        switch self {
        case .zhCN: return "简体中文"
        case .en: return "English"
        }
    }

    /// 语言切换按钮使用的两位大写代码（`ZH`/`EN`）。
    public var shortCode: String {
        switch self {
        case .zhCN: return "ZH"
        case .en: return "EN"
        }
    }
}

/// 线程安全语言快照：供非隔离的 `t()`/`pick()` 读取；可观察状态只在主线程更新。
private final class PGLanguageStore: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PGLanguage = .zhCN

    func current() -> PGLanguage {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ language: PGLanguage) {
        lock.lock()
        value = language
        lock.unlock()
    }
}

/// 文件内共享的语言快照实例。
private let languageStore = PGLanguageStore()

/// 语言状态用 `@Observable` 持有，SwiftUI 视图在 body 里调用 `PGI18n.t` 时会自动订阅，
/// 切换语言后整个界面即时重绘，而不是只刷新显式读取 `model.language` 的页面。
/// 可观察状态隔离在主线程；后台读取通过 `PGI18n.t()`/`pick()` 的线程安全快照完成。
@MainActor
@Observable
public final class PGLanguageState: @unchecked Sendable {
    /// 当前界面语言，默认简体中文；修改后由 `@Observable` 通知订阅视图刷新。
    public var language: PGLanguage = .zhCN {
        didSet { languageStore.set(language) }
    }

    /// 创建默认语言状态（`.zhCN`）。
    public init() {}
}

/// 文案目录由 `Resources/i18n/en.json` 与 `Resources/i18n/zh-CN.json` 两个文件承载，
/// 视图层用 messageKey 取当前语言的具体文案；动态插值文案走 `translateFunctionRule` 兜底。
public enum PGI18n {
    /// 当前界面语言的可观察状态；由 `PGPrefs` 写入并持久化（仅在主线程改写）。
    @MainActor public static let state = PGLanguageState()

    /// 当前界面语言的便捷读写入口；主线程读取可观察状态以触发 SwiftUI 重绘，后台线程读取线程安全快照。
    /// 主线程写入经可观察状态的 `didSet` 同步线程安全快照；后台写入先同步快照再切到主线程更新状态。
    public static var language: PGLanguage {
        get {
            if Thread.isMainThread {
                return MainActor.assumeIsolated { state.language }
            }
            return languageStore.current()
        }
        set {
            if Thread.isMainThread {
                MainActor.assumeIsolated { state.language = newValue }
            } else {
                languageStore.set(newValue)
                Task { @MainActor in state.language = newValue }
            }
        }
    }

    /// 按 messageKey 取当前语言文案；兼容旧调用直接传入中文原文（动态拼接场景）。
    /// 可在任意线程调用，读取锁保护的语言快照。
    public static func t(_ messageKey: String) -> String {
        guard !messageKey.isEmpty else { return messageKey }
        return EnglishCatalog.shared.localize(messageKey, language: language)
    }

    /// 仅当语言为英文时返回英文，否则返回中文（用作动态拼接的片段）。
    /// 可在任意线程调用，读取锁保护的语言快照。
    public static func pick(_ zh: String, _ en: String) -> String {
        language == .en ? en : zh
    }

    /// 返回 messageKey 在中文目录中的源文案（与当前语言无关），供状态层保存后再由展示层本地化。
    /// 不是目录键的输入原样返回。
    public static func source(_ messageKey: String) -> String {
        guard !messageKey.isEmpty else { return messageKey }
        return EnglishCatalog.shared.source(messageKey)
    }

}

/// i18n 目录单例：启动时加载中英文 JSON 并预编译动态正则规则；负责按语言查找文案、
/// 中文原文回查英文、函数式规则与正则模板兜底。可变缓存由内部递归锁保护。
final class EnglishCatalog: @unchecked Sendable {
    /// 进程内共享的目录实例。
    static let shared = EnglishCatalog()

    /// en.json: messageKey -> English；zh-CN.json: messageKey -> 简体中文。
    private let en: [String: String]
    private let zh: [String: String]
    /// 中文原文 -> messageKey（动态兜底规则里的中文片段靠它回查英文）。
    private let zhKey: [String: String]
    /// 预编译的（动态正则，英文模板）规则列表，按 `PGI18nDynamicRules.patterns` 顺序应用；编译失败的模式被跳过。
    private let rules: [(NSRegularExpression, String)]
    /// 捕获正则缓存锁，仅在读写缓存时短暂持有，正则匹配在锁外执行。
    private let regexLock = NSLock()
    /// 翻译结果缓存锁，翻译计算不在锁内执行，避免阻塞其他线程。
    private let cacheLock = NSLock()
    /// 动态捕获正则的编译缓存（按条目数淘汰最旧条目）；`failedCapturePatterns` 记录编译失败的模式以避免重复尝试。
    private var captureRegexCache = BoundedCache<String, NSRegularExpression>(maxEntries: 256)
    /// 已知无法编译的捕获模式集合，命中时直接返回 `nil`。
    private var failedCapturePatterns: Set<String> = []
    /// 英文翻译结果缓存：相同输入（含无法翻译的原样结果）直接复用，避免重复跑函数规则与正则。
    private var translationCache = BoundedCache<String, String>(maxEntries: 4096, maxCost: 1_000_000)
    /// 目录加载与失败信息的日志记录器。
    private static let logger = Logger(subsystem: "dev.polygate.app", category: "i18n")

    private init() {
        self.en = Self.load("en")
        self.zh = Self.load("zh-CN")
        var reverse: [String: String] = [:]
        for key in zh.keys.sorted() {
            guard let value = zh[key] else { continue }
            if let existing = reverse[value] {
                Self.logger.error("i18n zh-CN duplicate value \(value, privacy: .public) for keys \(existing, privacy: .public) and \(key, privacy: .public)")
            } else {
                reverse[value] = key
            }
        }
        self.zhKey = reverse
        var compiled: [(NSRegularExpression, String)] = []
        for pattern in PGI18nDynamicRules.patterns {
            do {
                let regex = try NSRegularExpression(pattern: pattern.0)
                compiled.append((regex, pattern.1))
            } catch {
                Self.logger.error("i18n dynamic pattern failed to compile \(pattern.0, privacy: .public): \(SensitiveText.errorDescription(error), privacy: .public)")
            }
        }
        self.rules = compiled
    }

    /// 从 bundle 的 `i18n/` 子目录加载指定名称的 JSON 字典；文件缺失或解码失败时记录错误并返回空字典。
    private static func load(_ name: String) -> [String: String] {
        guard let url = PGResourceBundle.bundle.url(forResource: name, withExtension: "json", subdirectory: "i18n") else {
            logger.error("i18n catalog \(name, privacy: .public) missing")
            return [:]
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            logger.error("i18n catalog \(name, privacy: .public) failed to load: \(SensitiveText.errorDescription(error), privacy: .public)")
            return [:]
        }
    }

    /// 返回 messageKey 对应的中文源文案；未知键原样返回。
    func source(_ key: String) -> String {
        zh[key] ?? key
    }

    /// messageKey（或旧式中文原文）→ 当前语言的具体文案。
    func localize(_ input: String, language: PGLanguage) -> String {
        if language == .en { return translate(input) }
        if let hit = zh[input] { return hit }
        return input
    }

    /// 将输入翻译为英文：逐行独立翻译（保留换行），每行依次尝试精确键、去空白后的键、
    /// 中文原文反查键、去空白反查键、纯 ASCII 快速返回、函数式规则、正则模板规则与末尾括号兜底；
    /// 全部未命中则原样返回。结果按输入缓存，计算期间不持有全局锁，可安全并发调用。
    func translate(_ input: String) -> String {
        if let cached = cachedTranslation(input) { return cached }
        if input.contains("\n") {
            let translated = input
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { translate(String($0)) }
                .joined(separator: "\n")
            storeTranslation(translated, for: input)
            return translated
        }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hit = en[input] {
            storeTranslation(hit, for: input)
            return hit
        }
        if let hit = en[trimmed] {
            storeTranslation(hit, for: input)
            return hit
        }
        if let key = zhKey[input], let hit = en[key] {
            storeTranslation(hit, for: input)
            return hit
        }
        if let key = zhKey[trimmed], let hit = en[key] {
            storeTranslation(hit, for: input)
            return hit
        }
        if trimmed.unicodeScalars.allSatisfy(\.isASCII) {
            storeTranslation(input, for: input)
            return input
        }
        if let dynamic = translateFunctionRule(trimmed) {
            storeTranslation(dynamic, for: input)
            return dynamic
        }
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        for (regex, template) in rules {
            if regex.firstMatch(in: trimmed, options: [], range: fullRange) != nil {
                let translated = regex.stringByReplacingMatches(in: trimmed, options: [], range: fullRange, withTemplate: template)
                storeTranslation(translated, for: input)
                return translated
            }
        }
        if let tail = translateParenthetical(trimmed) {
            storeTranslation(tail, for: input)
            return tail
        }
        storeTranslation(input, for: input)
        return input
    }

    /// 读取翻译结果缓存。
    private func cachedTranslation(_ input: String) -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return translationCache.get(input)
    }

    /// 写入翻译结果缓存；锁只覆盖缓存读写。
    private func storeTranslation(_ result: String, for input: String) {
        let cost = min(input.utf8.count + result.utf8.count + 64, translationCache.maxCost)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        translationCache.set(input, result, cost: cost)
    }

    /// 递归翻译文本并去除首尾空白，用于动态规则中嵌套翻译片段。
    private func translated(_ text: String) -> String {
        translate(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 用正则从文本中提取首个匹配的全部捕获组（第 0 组为整体匹配）；未参与匹配的组以空字符串占位。
    /// 编译结果缓存于 `captureRegexCache`，编译失败记入 `failedCapturePatterns` 并返回 `nil`；
    /// 仅缓存读写短暂加锁，正则匹配在锁外执行，避免阻塞其他线程。
    private func captures(_ pattern: String, _ text: String) -> [String]? {
        var cached: NSRegularExpression?
        regexLock.lock()
        if let existing = captureRegexCache.get(pattern) {
            cached = existing
        } else if failedCapturePatterns.contains(pattern) {
            regexLock.unlock()
            return nil
        }
        regexLock.unlock()

        let regex: NSRegularExpression
        if let cached {
            regex = cached
        } else {
            do {
                let compiled = try NSRegularExpression(pattern: pattern)
                regexLock.lock()
                captureRegexCache.set(pattern, compiled, cost: 1)
                regexLock.unlock()
                regex = compiled
            } catch {
                Self.logger.error("i18n dynamic capture pattern failed to compile \(pattern, privacy: .public): \(SensitiveText.errorDescription(error), privacy: .public)")
                regexLock.lock()
                failedCapturePatterns.insert(pattern)
                regexLock.unlock()
                return nil
            }
        }
        guard let match = regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        var groups: [String] = []
        for index in 0..<match.numberOfRanges {
            let range = match.range(at: index)
            if range.location == NSNotFound {
                groups.append("")
            } else if let swiftRange = Range(range, in: text) {
                groups.append(String(text[swiftRange]))
            } else {
                groups.append("")
            }
        }
        return groups
    }

    /// 时间线条目里的调用方名称：只翻译 PolyGate 生成的默认标签，用户配置的 Agent 名称原样保留。
    private func callerLabel(_ name: String) -> String {
        name == "外部调用方" ? "External caller" : name
    }

    /// 原型 `PG_I18N_RULES` 中以函数实现的动态规则。
    private func translateFunctionRule(_ trimmed: String) -> String? {
        if let m = captures(#"^已复制 (.+)$"#, trimmed) {
            return "Copied " + translated(m[1])
        }
        if let m = captures(#"^(\d+) 次调用$"#, trimmed) {
            return m[1] + (m[1] == "1" ? " call" : " calls")
        }
        if let m = captures(#"^(\d+) 个运行中$"#, trimmed) {
            return m[1] + (m[1] == "1" ? " running call" : " running calls")
        }
        if let m = captures(#"^(\d+) 个待授权$"#, trimmed) {
            return m[1] + (m[1] == "1" ? " pending approval" : " pending approvals")
        }
        if let m = captures(#"^(\d+) 个待处理请求$"#, trimmed) {
            return m[1] + (m[1] == "1" ? " pending request" : " pending requests")
        }
        if let m = captures(#"^(\d+) 个调用$"#, trimmed) {
            return m[1] + (m[1] == "1" ? " call" : " calls")
        }
        if let m = captures(#"^(\d+) 个进行中$"#, trimmed) {
            return m[1] + " in progress"
        }
        if let m = captures(#"^(\d+) 个调用 · (\d+) 个进行中$"#, trimmed) {
            return m[1] + (m[1] == "1" ? " call" : " calls") + " · " + m[2] + " in progress"
        }
        if let m = captures(#"^还有 (\d+) 次调用，在实时管道中查看全部$"#, trimmed) {
            return m[1] + (m[1] == "1" ? " more call — " : " more calls — ") + "open the live pipeline to see all"
        }
        if let m = captures(#"^(.+) 等 (\d+) 家$"#, trimmed) {
            let n = Int(m[2]) ?? 1
            return m[1] + " and " + String(max(0, n - 1)) + " more"
        }
        if let m = captures(#"^调用 #(\d+) · (.+?) → (.+?) · 模型 (.+?)(（调用方切换）)?$"#, trimmed) {
            let from = translated(m[2])
            let to = translated(m[3])
            let suffix = m[5].isEmpty ? "" : " (switched by caller)"
            return "Call #" + m[1] + " · " + from + " → " + to + " · model " + m[4] + suffix
        }
        if let m = captures(#"^调用 #(\d+) · (.+) → (.+)$"#, trimmed) {
            return "Call #" + m[1] + " · " + translated(m[2]) + " → " + translated(m[3])
        }
        if let m = captures(#"^由调用方 (.+) 切换本次调用的模型（ACP session config option: model）$"#, trimmed) {
            return "Switched by caller " + callerLabel(m[1]) + " for this invocation (ACP session config option: model)"
        }
        if let m = captures(#"^session/new：携带模型配置 model = (.+)（调用方「(.+)」切换）$"#, trimmed) {
            return "session/new: initial model config model = " + m[1] + " (switched by caller “" + callerLabel(m[2]) + "”)"
        }
        if let m = captures(#"^session/new：携带模型配置 model = (.+)（(.+) 切换）$"#, trimmed) {
            return "session/new: model config model = " + m[1] + " (switched by " + callerLabel(m[2]) + ")"
        }
        if let m = captures(#"^调用方「(.+)」切换模型：(.+) → (.+)（session/set_config_option · 仅本次调用生效）$"#, trimmed) {
            return "Caller “" + callerLabel(m[1]) + "” switched model: " + m[2] + " → " + m[3] + " (session/set_config_option · applies to this call only)"
        }
        if let m = captures(#"^调用方「(.+)」切换模型 → (.+)（session config option: model，仅本次调用生效）$"#, trimmed) {
            return "Caller “" + callerLabel(m[1]) + "” switched model → " + m[2] + " (session config option: model, applies to this call only)"
        }
        if let m = captures(#"^已为「(.+)」切换模型：(.+) → (.+)$"#, trimmed) {
            return "Switched model for “" + callerLabel(m[1]) + "”: " + m[2] + " → " + m[3]
        }
        if let m = captures(#"^模型列表加载失败：(.+)$"#, trimmed) {
            return "Failed to load models: " + translated(m[1])
        }
        if let m = captures(#"^最近失败: (.+)$"#, trimmed) {
            return "Last failure: " + translated(m[1])
        }
        if let m = captures(#"^Agent 配置变更应用失败：(.+)$"#, trimmed) {
            return "Agent config change could not be applied: " + translated(m[1])
        }
        if let m = captures(#"^配置变更应用失败：(.+)$"#, trimmed) {
            return "Config file change could not be applied: " + translated(m[1])
        }
        if let m = captures(#"^无法监听配置目录：(.+)$"#, trimmed) {
            return "Unable to watch the config directory: " + translated(m[1])
        }
        if let m = captures(#"^限额已写入 config\.json，但应用失败：(.+)$"#, trimmed) {
            return "Limits were saved to config.json, but applying failed: " + translated(m[1])
        }
        if let m = captures(#"^(.+) 无法解析：(.+)$"#, trimmed) {
            return translated(m[1]) + " could not be parsed: " + translated(m[2])
        }
        if let m = captures(#"^(.+) 读写失败：(.+)$"#, trimmed) {
            return translated(m[1]) + " read/write failed: " + translated(m[2])
        }
        if let m = captures(#"^配置无效：(.+)$"#, trimmed) {
            return "Invalid configuration: " + translated(m[1])
        }
        if let m = captures(#"^Agent id 已存在：(.+)$"#, trimmed) {
            return "Agent id already exists: " + m[1]
        }
        if let m = captures(#"^agents\.json 写入失败：(.+)$"#, trimmed) {
            return "Failed to write agents.json: " + translated(m[1])
        }
        if trimmed == "网关正在停止" {
            return "Gateway is stopping"
        }
        if trimmed == "未获取监听地址" {
            return "no listening address was obtained"
        }
        if let m = captures(#"^网关启动失败：(.+)$"#, trimmed) {
            return "Gateway failed to start: " + translated(m[1])
        }
        if let m = captures(#"^旧网关未能释放端口 (\d+)，无法切换运行时$"#, trimmed) {
            return "The old gateway did not release port " + m[1] + ", so the runtime could not be switched"
        }
        if trimmed == "网关未能及时停止" {
            return "Gateway did not stop in time"
        }
        if let m = captures(#"^网关异常退出：(.+)$"#, trimmed) {
            return "Gateway exited unexpectedly: " + translated(m[1])
        }
        if let m = captures(#"^未找到 Agent：(.+)$"#, trimmed) {
            return "Agent not found: " + m[1]
        }
        if let m = captures(#"^Agent 已停用：(.+)$"#, trimmed) {
            return "Agent disabled: " + translated(m[1])
        }
        if let m = captures(#"^探测模型超时（(.+)）$"#, trimmed) {
            return "Model discovery timed out (" + m[1] + ")"
        }
        if let m = captures(#"^探测模型失败：(.+)$"#, trimmed) {
            return "Model discovery failed: " + translated(m[1])
        }
        if let m = captures(#"^模型：(.+?)(（调用方切换）)?$"#, trimmed) {
            let suffix = m[2].isEmpty ? "" : " (switched by caller)"
            return "model: " + translated(m[1]) + suffix
        }
        if let m = captures(#"^cwd：(.+)$"#, trimmed) {
            return "cwd: " + (m[1] == "(继承)" ? "(inherited)" : m[1])
        }
        if trimmed == "权限模式：沿用 Agent 默认（未切换）" {
            return "Approval mode: inherit Agent default (no switch)"
        }
        if let m = captures(#"^权限模式：mode = (.+)（手动审批）$"#, trimmed) {
            return "Approval mode: mode = " + m[1] + " (manual approval)"
        }
        if let m = captures(#"^权限模式：mode = (.+)（自定义）$"#, trimmed) {
            return "Approval mode: mode = " + m[1] + " (custom)"
        }
        if trimmed == "ACP initialize：protocolVersion 1，clientCapabilities {}" {
            return "ACP initialize: protocolVersion 1, clientCapabilities {}"
        }
        if let m = captures(#"^session/update：文本块 \+(\d+) 字符$"#, trimmed) {
            return "session/update: text block +" + m[1] + (m[1] == "1" ? " character" : " characters")
        }
        if trimmed == "调用完成" {
            return "Call completed"
        }
        if let m = captures(#"^调用取消：(.+)$"#, trimmed) {
            return "Call cancelled: " + m[1]
        }
        if trimmed == "权限结果：cancelled" {
            return "Permission result: cancelled"
        }
        if let m = captures(#"^权限结果：cancelled（(.+)）$"#, trimmed) {
            switch m[1] {
            case "调用已取消": return "Permission result: cancelled (invocation cancelled)"
            case "调用结束": return "Permission result: cancelled (invocation ended)"
            case "子代理取消": return "Permission result: cancelled (subagent cancelled)"
            default: return nil
            }
        }
        if let m = captures(#"^tool_call (.+?)（([^（）]+)）$"#, trimmed) {
            return "tool_call " + m[1] + " (" + m[2] + ")"
        }
        if let m = captures(#"^session/request_permission：(.+)（(\d+) 个选项）$"#, trimmed) {
            return "session/request_permission: " + m[1] + " (" + m[2] + (m[2] == "1" ? " option)" : " options)")
        }
        if let m = captures(#"^将创建 Invocation（深度 (\d+)），启动独立子进程(.*)$"#, trimmed) {
            var tail = m[2]
            tail = tail.replacingOccurrences(of: " · 模型 未上报 · 沿用 Agent 默认配置", with: " · model not reported · using Agent default configuration")
            tail = tail.replacingOccurrences(of: " · session/new 将注入 polygate MCP（短期 token）", with: " · session/new injects polygate MCP (short-lived token)")
            tail = tail.replacingOccurrences(of: " · 叶子 Agent：mcpServers 为空", with: " · Leaf Agent: mcpServers is empty")
            return "Creates an Invocation (depth " + m[1] + ") and launches an isolated subprocess" + tail
        }
        if let m = captures(#"^查看 (.+) 详情$"#, trimmed) {
            return "View " + translated(m[1]) + " details"
        }
        if let m = captures(#"^子调用自现有节点：(.+)$"#, trimmed) {
            let name = m[1].replacingOccurrences(of: "（", with: " (").replacingOccurrences(of: "）", with: ")")
            return "Subcall from existing node: " + name
        }
        if let m = captures(#"^已(启用|停用)「(.+)」$"#, trimmed) {
            return "Turned " + (m[1] == "启用" ? "on" : "off") + " “" + m[2] + "”"
        }
        if let m = captures(#"^(.+)，请修改端口后重新保存并启动。$"#, trimmed) {
            return translated(m[1]) + "; change the port, then save and start again."
        }
        let linePrefixes: [(String, String)] = [
            ("用户 prompt:", "User prompt:"),
            ("思考:", "Thinking:"),
            ("助手消息:", "Assistant message:"),
            ("工具 ", "Tool "),
            ("计划: ", "Plan: "),
            ("权限: ", "Permission: "),
            ("通知: ", "Notice: "),
        ]
        for (prefix, replacement) in linePrefixes where trimmed.hasPrefix(prefix) {
            return replacement + String(trimmed.dropFirst(prefix.count))
        }
        return nil
    }

    /// 末尾兜底：`xxx（说明）` → `xxx (translated)`。
    private func translateParenthetical(_ trimmed: String) -> String? {
        guard let m = captures(#"^(.+?)（([^（）]+)）$"#, trimmed) else { return nil }
        var inner = m[2].trimmingCharacters(in: .whitespacesAndNewlines)
        var translatedInner = false
        if inner.unicodeScalars.first.map({ (0x4E00...0x9FFF).contains($0.value) }) == true {
            inner = translated(inner)
            translatedInner = true
        }
        if translatedInner, let first = inner.first, first.isUppercase, inner.count > 1, !inner.hasPrefix("ACP"), !inner.hasPrefix("MCP"),
           !inner.hasPrefix("API"), !inner.hasPrefix("HTTP"), !inner.hasPrefix("CLI"), !inner.hasPrefix("JSON") {
            inner = first.lowercased() + inner.dropFirst()
        }
        return translated(m[1]) + " (" + inner + ")"
    }
}
