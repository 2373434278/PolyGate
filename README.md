<div align="center">

# PolyGate

**本机 Agent 网关：把本机 ACP Agent 安全地暴露为 MCP 工具，并保留每一次人工权限审批**

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-000000?logo=apple&logoColor=white)](#环境要求)
[![Swift](https://img.shields.io/badge/Swift-6.1-orange?logo=swift&logoColor=white)](#环境要求)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![MCP](https://img.shields.io/badge/MCP-Streamable%20HTTP-6f42c1)](#mcp-接口)
[![ACP](https://img.shields.io/badge/ACP-Agent%20Client%20Protocol-0a84ff)](#权限审批模式)
[![CI](https://github.com/2373434278/PolyGate/actions/workflows/ci.yml/badge.svg)](https://github.com/2373434278/PolyGate/actions/workflows/ci.yml)

简体中文 | [English](README.en.md)

[功能特性](#功能特性) · [界面截图](#界面截图) · [架构与流程](#架构与流程) · [快速开始](#快速开始) · [安装包](#安装包推荐) · [一键安装](#一键安装curl) · [应用更新](#应用更新) · [版本更新记录](#版本更新记录) · [CI 与发布](#ci-与发布) · [包结构与项目结构](#包结构与项目结构) · [测试](#测试) · [贡献](#贡献)

</div>

PolyGate 是一个 macOS 原生 SwiftUI 应用，也是本机 Agent-to-Agent 网关。外部 MCP 客户端（Claude Code、Codex、Cursor 等）通过本地 Streamable HTTP 端点连接 PolyGate，用 `polygate_list_agents` 发现本机 ACP Agent，用 `polygate_call_agent` 发起调用；PolyGate 负责拉起 ACP 子进程、编排调用链、转发权限审批请求、注入调用级短期凭证并把每次调用投影到实时管道中。

网关只监听 `127.0.0.1`，所有请求必须携带 `ingressToken`；每个嵌套调用都会拿到一把与调用树绑定的短期 token，在终态立即撤销。每个 Agent 的审批模式可在 `agents.json` 的 `approvalMode` 中配置（默认 `manual`：Claude Agent 等策略表内 Agent 在 `session/prompt` 之前切换到手动模式，如 Claude 的 `default` / Manual；也可显式选择 `agent-default` 或 `mode:<id>`），每次调用还可通过 MCP 参数 `approval_mode` 或调用面板单独覆盖。权限请求会以审批卡片呈现，无论何种审批模式都**不会自动放行**。

## 界面截图

> 应用截图取自 macOS 深色模式、简体中文界面，应用版本 `0.1.3`。

### 实时管道：拓扑与调用检查器

实时拓扑仅展示进行中的调用：左侧调用方到 PolyGate 为单线并按调用者着色，右侧按目标 Agent 独立配色，圆形粒子沿调用链路滑动；右侧调用检查器展示模型 `default`、时间线事件与 `end_turn` 结束原因：

![实时管道与时间线](docs/screenshots/pipeline.png)

### 手动权限审批

Agent 发出 `session/request_permission` 后，工作台在拓扑与调用检查器中同步显示 `Agent 请求授权` 卡片；示例选项为 ACP 会话返回的 `允许本次` / `始终允许` / `拒绝`。选择结果以 `selected(optionId)` 原样回传；超时或取消一律按 `cancelled` 处理，绝不自动放行：

![等待手动权限审批](docs/screenshots/permission.png)

### 发起调用与真实预检

调用面板选择目标 Agent 与模型、按次覆盖审批模式，并实时预览调用链路与固定预检结果；预检通过并确认后才启动真实 ACP 子进程：

![发起调用与预检](docs/screenshots/invoke-sheet.png)

### 联网资源库

内置 31 项资源（18 个 ACP Agent、8 个 MCP Server、5 篇文档），支持在线同步、搜索与源码构建：

![联网资源库](docs/screenshots/library.png)

### Agents

登记本机 ACP Agent 命令、探测能力与模型、编辑并管理图标与启用状态：

![Agents 页面](docs/screenshots/agents.png)

### 设置

网关启停、端口、入口地址与凭据、一键复制的 MCP 配置 JSON，以及短期 Token 生命周期说明：

![设置页面](docs/screenshots/settings.png)

## 功能特性

- **MCP 网关**：内置 Streamable HTTP MCP Server，提供 `polygate_list_agents` 与 `polygate_call_agent`；仅监听 `127.0.0.1`，入口校验 Bearer `ingressToken`。
- **ACP Agent 调度**：支持注册任意本机 ACP Agent 命令（Claude Agent、Codex、Gemini CLI、goose、Qwen Code 等），通过 stdio JSON-RPC 驱动 `initialize`、`session/new`、`session/prompt`。
- **可选择的审批模式**：每个 Agent 可配置 `approvalMode`（默认 `manual`，对策略表内的 Agent 在 `session/new` 之后、模型配置与 `session/prompt` 之前切换到手动审批模式；`agent-default` 沿用 Agent 自身默认；`mode:<id>` 切换到会话公布的模式），每次调用可通过 `approval_mode` 覆盖；`session/request_permission` 转成审批卡片，`selected(optionId)` 原样回传，超时取消调用。
- **调用安全链**：`TargetValidation → RecursionGuard → ConcurrencyGate → Execute`。拒绝调用自身、循环递归与超过 `maxDepth` 的调用；达到 `maxConcurrent` 时返回 `BUSY`（不排队）。
- **凭证隔离**：`TokenVault` 管理短期调用凭证；每次调用生成 32 字节随机 token 并注入该会话的 `mcpServers` 配置，使子 Agent 能回调 PolyGate 发起嵌套调用，终态自动撤销；设置页提供审计记录与验票。
- **可观测流水线**：实时拓扑（仅展示进行中的调用，调用方单线汇入、目标 Agent 独立配色与流转粒子）、调用列表、调用会话、时间线、工具调用卡片、ACP 协议帧检查器、上下文与权限请求进度。
- **调用历史与累计使用统计**：每次进入终态（completed / failed / cancelled）的调用在终态事件发布前写入数据目录的 `history.jsonl`（元数据、提示词、输出全文与 token 用量，单行 UTF-8 JSON，原子追加/重写）；落盘前会把规则可识别的密钥（供应商 API key、PEM 私钥、JWT、URL 密码与敏感赋值）替换为不可逆占位符 `[REDACTED:<KIND>:<n>]`，实时流水线不受影响；旧历史在首次加载时按同样规则原地脱敏重写。MCP 错误载荷、界面错误/致命横幅与日志共用同一套脱敏规则，并先移除 ANSI/CSI/OSC 序列、控制字符及 bidi/零宽不可见字符，输出单行安全文本。重启后自动恢复最近 5000 条记录，超出后裁剪最旧记录并以原子替换重写。侧边栏「调用历史」页展示累计调用、成功率、累计耗时与使用过的 Agent 数，按 Agent 汇总调用次数/成功率/平均耗时/最近调用，并支持状态筛选、Agent 筛选、全文搜索与记录详情查看。
- **菜单栏拓扑面板**：macOS 系统菜单栏常驻应用图标，仅显示图标不显示文字，当前主路由链 `调用方 → PolyGate → 目标 Agent` 写入图标无障碍标签。悬停或点击图标弹出居中于状态项下方、无标题栏的拓扑面板（悬停预览不抢焦点，点击固定后可键盘操作，Escape 关闭），展示网关状态、当前调用计数摘要（总调用数、运行中、待授权）、带多色连线与滑动圆圈且仅显示进行中调用的缩略拓扑、调用者图例与默认展示 3 行、超出后仅在列表内部上下滚动的可定位调用列表；点击路线或「在实时管道中查看」一键进入完整拓扑，选中对应调用并展开检查器，或关闭检查器定位到完整拓扑画布。
- **配置热重载与可调限额**：`ConfigDirectoryWatcher` 300 ms 防抖同步 `config.json` 与 `agents.json`；前 6 项 GatewayLimits 可在设置页「可调限额」修改，保存后重建运行时生效；调用进行中时配置文件变更延迟应用，非法外部修改被拒绝并保留当前配置。每次成功写入或加载合法内容后同目录保存 `<name>.last-good`（0600）；仅启动阶段遇到数据损坏且 last-good 有效时，才先备份损坏文件为 `<name>.corrupt-<timestamp>`，再用 last-good 原子恢复并继续启动，同时显示可关闭的错误提示；last-good 缺失/无效或 I/O/权限错误仍保持阻断且不覆盖原文件。
- **ACP 协议层**：ACP JSON-RPC 类型与 Codable 语义来自 vendored `ACPModel`（[`aptove/swift-sdk`](https://github.com/aptove/swift-sdk) v0.2.5，Apache-2.0）；严格 stdio 传输、进程监管、权限审批、发送帧脱敏与顺序保证仍由 PolyGate 自有实现保留。
- **子代理可观测性**：支持 ACP v1 Subagent Sessions opt-in，展示子代理层级、标题/描述/状态、能力与上下文用量、子会话时间线与 `session_message` 会话消息；支持子代理权限审批与定向取消。
- **Agents 管理**：添加/编辑/删除本机 Agent，探测版本、能力与模型列表，提供 `发起调用测试`；活动调用期间锁定命令编辑与删除。
- **联网资源库**：内置 18 个 ACP Agent、8 个 MCP Server、5 篇文档目录，支持在线同步、在线配置与源码构建安装流程。
- **托管 Bun 运行时与插件市场**：应用内按当前架构下载并校验固定版本的 Bun（断点续传、SHA-256、解压、`lipo` 架构校验、覆盖 `node:fs`/`node:async_hooks`/`fetch` 的离线自检），支持修复、更新、回退、卸载与启动对账；资源库新增「插件市场」分类，展示内置清单与 Ed25519 验签的远端索引，可按 npm 精确版本安装/更新/卸载 JS/TS ACP 插件并登记为 Agent（安装前检查冷静期、弃用与 npm 安全公告），缺失或损坏的运行时/插件在调用前以 `RUNTIME_NOT_INSTALLED` / `PLUGIN_NOT_INSTALLED` / `PLUGIN_INTEGRITY_FAILED` / `PLUGIN_INCOMPATIBLE` 拒绝，绝不回退宿主 `bun` / `node` / `npx`。
- **桌面体验**：SwiftUI 单窗口工作台，简体中文 / English 双语，自动 / 浅色 / 深色外观，可折叠侧栏，窄窗口下页头、统计卡与工具栏自适应压缩以保持检查器与顶栏控件完整可见。
- **应用更新**：打包应用启动后及每 24 小时查询 GitHub 最新正式 Release，发现新版本后自动下载、校验、原位替换并重启；仅在无进行中调用时重启，设置页提供当前版本、自动更新开关与「检查更新」。

## 架构与流程

### 系统架构

![PolyGate 系统架构图](docs/diagrams/architecture-zh.png)

入口组合根见 `Sources/PolyGateApp/AppContainer.swift`：`ConfigStore → JSONAgentRegistry → TokenVault / EventBus / PermissionBroker / GatewayEndpoint / ACPAgentSessionFactory / InvocationCoordinator / InvokeAgent / MCPServerHost / IngressAuthenticator / GatewayHost → AppRuntime → AppModel`。

应用内自动更新位于 `Sources/PolyGateAdapters/Update/` 与 `Sources/PolyGateUI/App/Controllers/UpdateController*.swift`：`GitHubAppUpdater` / `UpdateController` 查询最新正式 Release，`UpdateChecksums`、`UpdatePackageVerifier` 与 `UpdateWorkspace` 校验并暂存下载包，随后由 `UpdateInstaller` / `UpdateInstallHelperScript` 在目标应用同目录备份、替换、验签、重启或回滚；`AppContainer` 同时装配 `ConfigDirectoryWatcher` 以支持配置热重载与运行期重建。

托管运行时与插件由 `Sources/PolyGateCore/Runtime/ManagedRuntimeCoordinator*.swift` 统一负责状态机与单飞操作：`BunRuntimeInstaller`（固定版本 plan、HTTPS `github.com` 白名单、流式 SHA-256、`ditto` 解压、`lipo` 架构校验、自检）、`BunRuntimeFileStore`（`runtimes/` 与 `plugins/` 目录原子提交与启动清理）、`BunPluginMaterializer`（`bun add --exact --ignore-scripts`、入口真实路径校验）与 `PluginMarketplaceClient`（Ed25519 验签与已验签缓存）；`ACPAgentSessionFactory` 通过 `AgentLaunchResolving` 将绑定插件的 Agent 启动计划解析为托管 Bun 与插件入口，权限策略仍按原始 `AgentConfig.libraryId` 匹配，token 仍只在 `session/new` 注入。

### 一次调用的时序（含审批模式选择）

![一次调用的时序（含审批模式选择）](docs/diagrams/sequence-zh.png)

### 调用状态与取消

- 调用主流程顺序固定为：调用参数校验（含 MCP 策略对 `approval_mode` 的校验）→ `session/new` → 审批模式处理（`manual` / `agent-default` / `mode:<id>`）→ 显式模型配置（如有）→ `.prompting` → `session/prompt` → 终态。命中 `PermissionModePolicy` 且受手动审批约束的 Agent 若被 MCP 覆盖为 `agent-default` 或放宽审批的 `mode:<id>`，在创建会话前即以 `PERMISSION_MODE_UNAVAILABLE` 拒绝。
- 请求权限只在 `prompting` / `waitingForPermission` 状态下被接受；重复 ID、终态、取消中或状态不符的请求直接被拒绝/回以取消。
- 权限等待期间用户点击「取消调用」或超过 `permissionTimeout` 时，PolyGate 向 Agent 回 `cancelled` 并取消调用；**不会自动选择允许**。
- 活动调用、待处理权限、事件历史与短期 Token 的变更都会经 `EventBus` 投影到工作台。

### ACP 子代理会话（v1）

- `initialize` 显式声明 `protocolVersion: 1`、`clientCapabilities.subagents: {}` opt-in 与 `clientInfo`，不声明 `fs` / `terminal` 能力。
- `session/update` 按外层 `params.sessionId` 校验归属；`subagent_update` 声明子会话并应用字段 patch（`title`、`description`、`capabilities`、`state`、`cwd`、`additionalDirectories`），子会话只能声明一次且不可移动或成环。
- 子代理更新支持消息/思考/工具调用/计划/上下文用量/通知/`state_update`，以及 `session_message` / `session_message_chunk` 会话消息；根与各子代理的流状态、工具调用合并与会话消息相互隔离，子代理条目前缀为 `subagent:<sessionId>:`。
- 子代理权限请求保留各自作用域；仅当根调用活跃且子代理声明 `capabilities.cancel` 时可取消，PolyGate 先取消该子代理待决权限，再向 Agent 发送仅针对该子会话的 `session/cancel`，不结束根调用。
- 生命周期边界：子代理与根共用同一个 ACP 子进程；根 `session/prompt` 响应到达即完成事件流并在清理时 `shutdown` 进程，不延长进程或保留后台连接。终态后到达的子代理事件被丢弃，UI 显示「连接已断开 / 状态未确认」。

### 权限审批模式

策略表定义在 `Sources/PolyGateDomain/Permission/PermissionModePolicy.swift`，按 `libraryId` 以及命令行可执行文件别名（如 `claude-agent-acp`、`codex-acp`）匹配：

| Agent | 手动模式（`configId` / 模式值） | 策略 |
| --- | --- | --- |
| Claude Agent（`acp-claude`） | `mode` / `default`（显示名 Manual） | `manual` 时切换到手动审批模式 |
| Gemini CLI（`acp-gemini`） | `mode` / `default` | `manual` 时切换到手动审批模式 |
| goose（`acp-goose`） | `mode` / `approve` | `manual` 时切换到手动审批模式 |
| Codex（`acp-codex`） | `mode` / `read-only` | `manual` 时切换到手动审批模式；策略标注最低版本 `2.0.0` |
| Qwen Code（`acp-qwen`） | `mode` / `default` | `manual` 时切换到手动审批模式 |
| Cursor（`acp-cursor`） | `mode` / — | 策略标记为不支持，`manual` 下不切换 |
| Amp（`acp-amp`） | `permission` / — | 策略标记为不支持，`manual` 下不切换 |
| OpenCode / Cline / OpenCodeReview | — | 策略标记为不支持，`manual` 下不切换 |
| Kimi Code / Kilo / Mistral Vibe / Pi / DeepAgents / Crush | — | 策略标记为不支持，`manual` 下不切换 |

审批模式由两层决定：Agent 配置 `approvalMode` 提供默认值，调用参数 `approval_mode`（或调用面板的「审批模式」选择器）可逐次覆盖。省略调用参数时继承目标 Agent 的配置：

| 取值 | 行为 |
| --- | --- |
| `manual`（旧配置缺省值） | 对策略表内 Agent 切换到手动审批模式；策略不支持的 Agent 保持其自身默认行为，不发送切换请求 |
| `agent-default` | 不发送模式切换请求，沿用 Agent 会话自身默认审批行为 |
| `mode:<id>` | 切换到目标会话在 `configOptions` / legacy `modes` 中公布的指定模式（例如 Claude 的 `acceptEdits` 或 `bypassPermissions`）；Agent 配置与调用面板中显式选择的 `mode:` 值优先于策略表，不受 `manual` 策略约束。通过 MCP `polygate_call_agent` 覆盖受手动审批策略约束的 Agent 时，只允许省略参数、`manual` 或策略声明的模式（如 Claude 的 `default`、Codex 的 `read-only`），其他值在启动会话前以 `PERMISSION_MODE_UNAVAILABLE` 拒绝 |

实现要点：

- `ApprovalMode`（`Sources/PolyGateDomain/Permission/ApprovalMode.swift`）以字符串持久化：`manual`、`agent-default` 或 `mode:<id>`；`mode:` 前缀内 id 不能为空。
- MCP `polygate_call_agent` 的 `approval_mode` 接受上述三种格式；`ApprovalMode(rawValue:)` 解析失败或非字符串参数返回 `INVALID_PARAMS`。
- 手动审批策略保护：通过 MCP 调用命中 `PermissionModePolicy` 且 `requiresManualApprovalMode` 的目标 Agent 时，调用方不得将审批模式覆盖为 `agent-default` 或其他 `mode:<id>`（包括会放宽审批的 `acceptEdits`、`bypassPermissions` 等）；此类覆盖在创建会话前以 `PERMISSION_MODE_UNAVAILABLE` 拒绝，仅允许省略参数、`manual` 或策略声明的模式值。
- `ACPAgentSession` 解析 `session/new` 响应中的 `configOptions`（优先选择 `category == "mode"` 或 `id` 为 `mode` 的 select 配置，展开分组选项并去重），同时兼容 legacy `modes` / `session/set_mode`；可选模式及其名称保存在 `AgentObservedInfo.modeOptions`。
- `manual` 使用策略表的手动模式 id（Claude/Gemini/Qwen 为 `default`，goose 为 `approve`，Codex 为 `read-only`，后者校验最低版本 `2.0.0`）。
- 新会话没有 `currentValue` 时不会用旧值覆盖已观测模式；运行期间还处理 `config_option_update` 与 `current_mode_update` 通知并更新观测模型。
- 需要切换时，模式缺失、切换失败或会话未实现 `ApprovalModeConfigurable`，调用以 `PERMISSION_MODE_UNAVAILABLE` 在 `session/prompt` 之前失败。
- 成功处理后发布生命周期时间线：`manual` 为 `权限模式：mode = <id>（手动审批）`，`agent-default` 为 `权限模式：沿用 Agent 默认（未切换）`，自定义模式为 `权限模式：mode = <id>（自定义）`；工作台 `AgentObservedInfo.currentMode` 同步为实际模式。Agent 编辑器与卡片展示配置的 `approvalMode`，发起调用面板可在单次调用中覆盖。

## 快速开始

### 环境要求

- macOS 14.0（Sonoma）或更高版本；Apple Silicon 与 Intel 均可（Release 提供 arm64 + x86_64 通用二进制）。
- Xcode 26.3（Swift 6.2.4）或兼容的 Swift 6.2+ 工具链（CI 固定使用 `macos-15-intel` runner 上的 Xcode 26.3）。
- 首次构建需联网解析 SwiftPM 依赖；精确版本已在 `Package.resolved` 锁定。
- 至少一个本机 ACP Agent，例如 Claude Agent ACP。仓库内置「联网资源库」列有各 Agent 的安装提示与命令，例如 Claude Agent 对应上游分发包 `@agentclientprotocol/claude-agent-acp`（可用 `npx -y @agentclientprotocol/claude-agent-acp@0.120.1` 启动）。

### 安装包（推荐）

从 [GitHub Releases](https://github.com/2373434278/PolyGate/releases/latest) 下载 `PolyGate-<version>-macos-universal.pkg` 并双击打开，按系统「安装程序」向导依次点击「继续」→「同意」→「安装」，即可将 `PolyGate.app` 安装到 `/Applications`（Apple Silicon 与 Intel 通用）。安装完成后从「应用程序」启动 PolyGate。

- Release 同时提供 `PolyGate-<version>-macos-universal.zip` 与 `SHA256SUMS.txt`；`.zip` 供下方 curl 脚本使用，`SHA256SUMS.txt` 同时校验 `.zip` 与 `.pkg`。
- `.pkg` 内含欢迎页、MIT 许可协议与完成页。应用与安装包均为 ad-hoc 签名，未经 Apple Developer ID 签名与公证；从浏览器下载首次打开 `.pkg` 若被 Gatekeeper 拦截，请右键选择「打开」，或在「系统设置 → 隐私与安全性」中允许打开。安装时如提示管理员密码，请输入当前登录账户的密码。

### 一键安装（curl）

从 GitHub Release 安装最新版本（脚本自动解析 latest release 并下载 `PolyGate-<version>-macos-universal.zip`）：

```bash
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash

# 指定版本 / 安装目录
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash -s -- --version 0.1.3
POLYGATE_INSTALL_DIR="$HOME/Applications" curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash
```

脚本强制校验 `SHA256SUMS.txt`（缺失或校验失败即中止）与应用代码签名，安装到 `/Applications/PolyGate.app`（无写权限时回退到 `~/Applications`），不会自动移除隔离属性。Release 默认使用 ad-hoc 签名，未经 Apple Developer ID 公证，脚本会显式告警；设置 `POLYGATE_TEAM_ID` 可要求 Developer ID 团队签名并通过 Gatekeeper 校验。`install.sh --help` 列出全部选项；也可用 `POLYGATE_REPO`、`POLYGATE_VERSION`、`POLYGATE_INSTALL_DIR` 覆盖默认值。如从浏览器下载被 Gatekeeper 拦截，请右键「打开」或手动执行 `xattr -dr com.apple.quarantine /Applications/PolyGate.app`。

### 从源码构建并运行

```bash
git clone <repository-url> PolyGate
cd PolyGate
swift build
swift run PolyGate
```

也可以直接运行构建产物：

```bash
.build/arm64-apple-macosx/debug/PolyGate
```

发布构建：

```bash
swift run -c release PolyGate
```

打包通用 `.app`、zip 与 `.pkg` 安装包（arm64 + x86_64）：

```bash
./scripts/package-app.sh
# 可选参数：--version 0.1.3 --build 1 --output dist --skip-build
```

脚本会分别以 `arm64-apple-macosx14.0` / `x86_64-apple-macosx14.0` 构建 release，用 `lipo` 合并为通用二进制，收集 SwiftPM 生成的 `*.bundle`，写入 `Support/Info.plist` 的版本信息并默认做 ad-hoc 签名；随后用 `pkgbuild` 生成组件包、用 `productbuild` 组装带欢迎页/许可协议/完成页的 `.pkg`（默认安装到 `/Applications`）。可用环境变量 `POLYGATE_CODESIGN_IDENTITY`（默认 `-`，ad-hoc）、`POLYGATE_PKG_SIGN_IDENTITY`（默认不签名 pkg）与 `POLYGATE_NOTARY_PROFILE`（设置后执行公证与装订）覆盖签名配置。输出：

- `dist/PolyGate.app`
- `dist/PolyGate-0.1.3-macos-universal.zip`
- `dist/PolyGate-0.1.3-macos-universal.pkg`
- `dist/SHA256SUMS.txt`（同时包含 zip 与 pkg 的校验和）

`dist/` 已被 `.gitignore` 忽略。应用元信息在 `Support/Info.plist`（Bundle ID `dev.polygate.app`，版本 `0.1.3`，最低系统 `14.0`）。本地源码构建的 `PolyGate` 可执行文件旁必须保留 SwiftPM 生成的 `*.bundle` 资源包；`package-app.sh` 会自动把它们放入 `Contents/Resources`。

### 首次使用

1. 启动 PolyGate。工作台默认在 `127.0.0.1:7432` 启动网关，并在数据目录生成 `config.json`（含随机 `ingressToken`）。
2. 打开 **设置**，确认网关运行中，点击「一键复制 MCP 配置」获取完整 JSON；也可以复制入口 URL 与 token：
   ```json
   {
     "mcpServers": {
       "polygate": {
         "type": "http",
         "url": "http://127.0.0.1:7432/mcp",
         "headers": {
           "Authorization": "Bearer <ingressToken>"
         }
       }
     }
   }
   ```
3. 打开 **Agents**，确认已登记的本机 Agent 命令可用（例如 `/opt/homebrew/bin/claude-agent-acp`），或点击「添加 Agent」；模型探测和调用前预检会校验命令与工作目录。
4. 将上面的 MCP 配置加入外部 MCP 客户端（如 Claude Code、Codex、Cursor 等支持 Streamable HTTP 的客户端），随后即可调用 `polygate_list_agents` 与 `polygate_call_agent`。
5. 在工作台 **实时管道** 观察拓扑、会话、时间线与权限卡片；macOS 菜单栏常驻仅图标状态项（无障碍标签反映主路由链），悬停或点击图标在拓扑面板中查看网关状态、当前调用计数摘要、缩略拓扑、调用者图例与可定位调用列表，点击路线或「在实时管道中查看」可一键进入完整拓扑并定位调用（或关闭检查器）。在 **设置** 中可启停网关、改端口、验票、查看短期 Token 审计，并查看当前版本、切换自动更新或点击「检查更新」。

### 数据目录与便携运行

- 默认数据目录：`~/.polygate/`（隐藏目录）；首次启动若只存在旧目录 `~/Library/Application Support/PolyGate/`，会自动整体迁移。`ConfigDirectoryWatcher` 以 300 ms 防抖监听目录变化；非法外部修改被拒绝并保留当前配置与磁盘现状。每次成功写入或加载合法配置后同目录保存 `<name>.last-good`；仅启动阶段主文件损坏且 last-good 有效时，先备份为 `<name>.corrupt-<timestamp>`、用 last-good 原子恢复主文件并继续启动；last-good 缺失/无效或 I/O、权限错误时失败关闭，不覆盖主文件，运行期间的热重载非法修改也不会自动恢复。
- 可通过环境变量 `POLYGATE_DATA_DIR=/path/to/dir` 覆盖，用于测试、演示或隔离数据。例如：
  ```bash
  POLYGATE_DATA_DIR=/tmp/polygate-data swift run PolyGate
  ```
- 目录权限为 `0700`，文件权限为 `0600`；`config.json` 保存 `port`、`ingressToken` 与可调限额 `limits`，`agents.json` 保存已登记的 Agent 数组（含 `approvalMode`）。配置文件通过临时文件原子替换并回读校验；调用进行中时 `config.json` 的变更会延迟处理，空闲后重建运行时并保留网关运行状态。
- `updates/` 保存更新暂存目录、辅助安装脚本、安装日志与安装结果文件。
- 托管运行时与插件数据位于同一目录：`runtimes/state.json`、`runtimes/bun/<version>/bun`（`0700`）、`plugins/state.json`、`plugins/<pluginID>/<version>/`（含精确版 `package.json`、`bun.lock`、禁用自动安装的 `bunfig.toml` 与 `node_modules/`）、`runtime-cache/bun/` 与 `marketplace/index.json`（已验签索引缓存）。`runtimes/.staging`、`.trash` 与对应插件临时目录在启动时清理，元数据通过 `AtomicFileStore` 原子写并回读。

### 应用更新

打包后的应用会在启动后延迟检查，并默认每 24 小时查询一次 GitHub 最新正式 Release（跳过 prerelease 与 draft）：

- 仅使用正式稳定版，资产固定为 `PolyGate-<version>-macos-universal.zip` 与 `SHA256SUMS.txt`，资产 URL 必须为 `https://github.com/...`。
- 下载后依次校验：zip 的 SHA-256 与 `SHA256SUMS.txt` 条目、`/usr/bin/ditto` 解压后包内 `PolyGate.app` 的 bundle id（`dev.polygate.app`）、`CFBundleShortVersionString`、`LSMinimumSystemVersion`、`lipo` 当前架构与 `codesign --verify --deep --strict`；校验过程不执行下载包中的代码。
- 校验通过后，仅当没有进行中的调用时启动辅助脚本：等待旧进程退出（最长 60 秒），在目标 `.app` 同目录备份原应用、复制新应用并再次验签、原位替换并自动重启；失败时回滚并保留原应用，重启后设置页显示失败原因。新应用启动完成后写入 `updates/startup-confirmed.txt`（内容 `<version>\n`，权限 `0600`），辅助脚本最长等待 60 秒确认后才标记成功并清理旧应用备份；未确认、新进程提前退出或 3 秒内未观察到进程会写入 `startup-failed` / `launch-failed`，回滚并重启旧应用。结果记录在数据目录 `updates/install-result.txt`，成功结果由新版本读取后删除，失败结果保留以抑制同一版本的自动重试。
- 更新包保留数据目录（包括 `POLYGATE_DATA_DIR` 覆盖值）。应用必须位于当前用户可写目录（如 `/Applications` 或 `~/Applications`），且不能是开发构建；只读位置或开发构建会禁用自动更新并显示原因，不会请求管理员权限或提权安装。
- 设置页「检查更新」会立即执行同一流程，无论自动更新开关是否开启，发现新版本都会下载、校验、安装并重启；自动检查发现安装失败过的同一版本会跳过，手动检查会清除失败标记后重试。
- 当前 `v0.1.2` 起内置自动更新器；`v0.1.1` 及更早版本不包含更新器，需先通过 `.pkg`/`.zip` 手动安装一次带更新器的版本（例如 `v0.1.2`），之后才能自动更新。更新完整性依赖 HTTPS、Release 同源 `SHA256SUMS.txt` 与本地签名校验，不引入 Sparkle 与 Apple Developer ID；发布者身份依赖 GitHub 仓库权限与 TLS。

## 版本更新记录

完整、面向用户的版本更新记录见 Web 站点的「更新记录」页面（`PolyGateWeb/` 的 `/changelog/` 路由）及仓库的 [GitHub Releases](https://github.com/2373434278/PolyGate/releases)；每个版本的 Release 正文源自仓库内的 `docs/release-notes/v<version>.md`，摘要如下：

| 版本 | 日期 | 主题 |
| --- | --- | --- |
| `v0.1.3` | 2027-01-01 | 跨页顶部状态栏与紧凑路由拓扑、系统菜单栏图标化拓扑面板、工作台界面全面对齐原型（流水线拓扑/管道图/列表视图、Agents 卡片与库工具栏） |
| `v0.1.2` | 2027-01-01 | 应用内自动更新、可配置审批模式（`manual` / `agent-default` / `mode:<id>` 与 MCP 策略保护）、配置热重载与可调限额、Qwen Code 策略、设置页整合 |
| `v0.1.1` | 2026-12-31 | ACP 子代理会话（v1）、采用 ACPModel 协议层、macOS `.pkg` 安装包发布 |
| `v0.1.0` | 2026-12-31 | 首个公开版本：MCP 网关、调用安全链、人工审批、凭证隔离、实时管道与联网资源库 |

## CI 与发布

- **CI（`.github/workflows/ci.yml`）**：在 push 到 `main`、Pull Request 和手动触发时运行，使用 GitHub 托管 `macos-15-intel` runner，切换到 Xcode 26.3（Swift 6.2.4）执行 `swift build` 与 `swift test`，再调用 `scripts/package-app.sh` 生成通用 `.app`、zip 与 `.pkg`，校验双架构、ad-hoc 签名、`.pkg` 载荷（应用架构、版本、`/Applications` 安装位置、许可协议）与 SHA-256 后上传构建产物（保留 7 天）。真实 `claude-agent-acp` 集成测试在 CI 中保持跳过。
- **自动发布（`.github/workflows/release.yml`）**：推送 `v*` tag 或手动触发时运行。先校验 tag 与 `Support/Info.plist` 中 `CFBundleShortVersionString` 一致（tag 必须为 `v<version>`），执行构建、测试与通用打包，然后创建或更新 GitHub Release，上传 `PolyGate-<version>-macos-universal.pkg`、`PolyGate-<version>-macos-universal.zip` 与 `SHA256SUMS.txt`（`CFBundleVersion` 使用 GitHub Actions `run_number`）。Release 正文优先读取 `docs/release-notes/v<version>.md`，缺失时回退 GitHub 自动生成说明。发布 tag 包含 `-`（如 `v0.2.0-beta.1`）时自动标记为 prerelease；`install.sh` 与内置自动更新器默认使用最新正式 Release，更新器并用其中的 `SHA256SUMS.txt` 校验下载的 zip。
- **发布新版本**：

  ```bash
  # 1. 更新 Support/Info.plist 的 CFBundleShortVersionString（例如 0.1.3 → 0.2.0）
  # 2. 编写 docs/release-notes/v0.2.0.md，填写用户可见的更新内容
  # 3. 提交并推送
  git commit -am "release: v0.2.0"
  git push origin main
  # 4. 推送匹配 tag，触发 Release workflow
  git tag v0.2.0
  git push origin v0.2.0
  ```

  手动触发 `Release` workflow 时使用当前 `Support/Info.plist` 版本创建或更新 `v<version>` tag 对应的 Release。

## MCP 接口

- **端点**：`http://127.0.0.1:7432/mcp`（端口可改，范围 `1024...65535`，默认 `7432`）。
- **协议**：MCP Streamable HTTP，Server 名称 `PolyGate`，版本 `0.1.3`。
- **鉴权**：每个请求必须带 `Authorization: Bearer <ingressToken>`；缺失或无效返回 `401 {"error":"unauthorized"}`，不发送 `WWW-Authenticate`（避免客户端误入 OAuth 发现流程）。其他路径返回 404。
- **暴露工具**：

| 工具 | 描述 | 输入 |
| --- | --- | --- |
| `polygate_list_agents` | 列出调用方可见的已启用 Agent（排除调用方自身，按名称/ID 排序），返回 JSON 数组，元素含 `id`、`name`、`model`、`models`、`approvalMode`、`modes`、`modeOptions`、`currentMode` | 无参数；`additionalProperties: false` |
| `polygate_call_agent` | 调用另一个已登记 Agent，传入文本 prompt 并返回最终响应 | `agent`（必填）、`prompt`（必填）、`cwd`（可选）、`model`（可选）、`approval_mode`（可选：`manual` / `agent-default` / `mode:<id>`，省略则继承目标 Agent 的 `approvalMode`；受手动审批策略约束的 Agent 仅允许省略、`manual` 或策略声明的模式）；`additionalProperties: false` |

`polygate_call_agent` 在进入 `InvocationCoordinator` 前会顺序执行：`TargetValidation`（不存在/已停用检查）→ `RecursionGuard`（拒绝自调用、调用环与超深度）→ `ConcurrencyGate`（并发满载返回 `BUSY`，不排队）→ `ExecuteInvocation`（校验调用方、解析工作目录、启动并等待调度）。

## 权限与安全模型

- **绑定回环**：网关只绑定 `127.0.0.1`，不提供 TLS；设计目标是本机使用，不应暴露到局域网或公网。
- **两层 Token**：
  - `ingressToken`：外部 MCP 客户端访问 PolyGate 的静态入口凭证，保存在本机 `config.json`，界面默认掩码显示。
  - 短期调用 Token：每次会话创建时由 `TokenVault` 铸造（32 字节随机值，base64url 编码），绑定 `CallerContext(source: .agent, parentInvocationID, depth)`，注入 ACP 会话的 MCP `headers.Authorization`，在调用终态撤销；审计记录可见于设置页。
- **审批模式**：Agent 默认 `manual`（支持的 Agent 在 prompt 前切换到手动审批模式）；用户可在 Agent 配置（`agents.json` 的 `approvalMode`）或单次调用（`approval_mode` / 调用面板）中显式选择 `agent-default` 或 `mode:<id>`。无论何种模式，`session/request_permission` 都不会被自动允许；超时和取消都会取消调用并把结果回传 `cancelled`。
- **托管运行时与插件供应链**：托管 Bun 的信任锚为应用内固定 plan（版本、每架构资产 URL、SHA-256 与大小），资产只允许 `https://github.com/...`；持久化在状态文件或安装标记中的运行时计划不构成信任锚，仅当与内置固定计划完全一致时复用，否则回退内置固定计划；下载（支持断点续传与重试）、校验、解压、架构或离线自检任一步失败都会删除暂存并失败关闭；运行时更新只接受已过 48 小时冷静期的 GitHub 正式 Release，并保留上一版本用于回退或损坏自动回退，更新检查失败附带结构化诊断。插件只接受已验签市场索引（受信任公钥来自 Info.plist，缺失即失败关闭）或内置清单中的 npm 精确版本，安装前检查发布冷静期、弃用标记与 npm advisories，安装时禁用依赖生命周期脚本并校验安装版本与锁文件，入口必须是插件根目录内的普通文件；运行时与插件的安装/更新/卸载只能由显式用户操作触发，状态提交与卸载在独占变更许可下进行，存在活动调用时最多等待 60 秒排空，超时仍占用则拒绝且不无限排队；不存在宿主 `bun` / `node` / `npx` 回退路径。启动对账会清理过期的依赖缓存与续传缓存。
- **资源限额**（`GatewayLimits` 默认值；前 6 项可在设置页「可调限额」直接修改并写入 `config.json` 的 `limits`，保存后重建运行时生效；其余内部限额固定）：

| 配置项 | 默认值 | 含义 |
| --- | --- | --- |
| `maxConcurrent` | `16` | 同时运行的调用上限（可调，1–256） |
| `maxDepth` | `4` | 嵌套调用最大深度（可调，1–32） |
| `invocationTimeout` | `300s` | 单次调用无进展超时（可调，1–86400 秒；会话事件、协议帧、权限处理会重置计时） |
| `permissionTimeout` | `120s` | 权限请求等待超时（可调，1–86400 秒） |
| `maxPromptBytes` | `64000` | prompt 字节上限（可调，1024–16777216 B） |
| `maxOutputCharacters` | `32000` | 输出文本字符上限（可调，1000–10000000 字符） |
| `eventHistoryLimit` | `500` | 事件历史上限（固定） |
| `finishedRootLimit` | `50` | 已结束根调用保留上限 |
| `maxLineBytes` | `4 MiB` | ACP 单行帧上限 |
| `stderrRingBytes` | `16 KiB` | stderr 环形缓冲上限 |

### 已知限制

- 仅提供 macOS 桌面应用与 SwiftPM 工程；不提供 Windows / Linux 版本。
- 插件市场当前只收录经 Bun 1.5.0 实际验证的 npm ACP 包；依赖原生模块、安装期脚本或宿主 CLI 的条目保留原有探测/安装路径。内置清单与远端签名索引的发布托管、签名私钥由仓库外发布配置管理；受信任公钥通过 `Support/Info.plist` 的 `PolyGateMarketplaceTrustedKeys` 注入，缺失时远端市场失败关闭。
- 网关为明文 HTTP 且仅监听回环地址，不适用于跨主机访问。
- 策略标记为不支持的 ACP Agent 在 `manual` 下不会被强制切换手动审批模式，其权限行为取决于 Agent 自身实现；选择 `agent-default` 时所有 Agent 都不切换，权限行为完全由 Agent 自身默认配置决定。选择 `mode:<id>` 时模式 id 必须由目标会话公布，否则调用在 prompt 前以 `PERMISSION_MODE_UNAVAILABLE` 失败；受手动审批策略保护的 Agent 通过 MCP 覆盖时仍受策略表约束。
- Release 提供的 `.pkg` 与 `.app` 使用 ad-hoc 签名，未进行 Apple Developer ID 签名与公证；如遇 Gatekeeper 提示，需右键「打开」、在「隐私与安全性」中允许，或移除隔离属性。
- 内置自动更新仅支持 GitHub 正式 Release，要求应用为带更新器的打包构建并位于当前用户可写目录；`v0.1.1` 及更早版本需手动安装首个带更新器的版本（例如 `v0.1.2`）。ad-hoc 签名下更新包完整性由 HTTPS、`SHA256SUMS.txt` 与本地 `codesign --verify` 保证，不代表 Apple Developer ID 身份认证。
- 真实 `claude-agent-acp` 集成测试默认跳过，需显式设置环境变量并安装可执行文件后运行（见[测试](#测试)）。

## 包结构与项目结构

### Swift Package 目标

工程是单一 Swift Package（`Package.swift`，`swift-tools-version: 6.1`），平台 `macOS 14+`，产品为可执行文件 `PolyGate`。依赖精确锁定：

| 依赖 | 版本 | 用途 |
| --- | --- | --- |
| `modelcontextprotocol/swift-sdk` | `0.12.0` | MCP 协议模型与 Streamable HTTP Server |
| `hummingbird-project/hummingbird` | `2.30.0` | 本地 HTTP 网关（`GatewayHost`） |
| `aptove/swift-sdk` `ACPModel` | `v0.2.5`（vendored，Apache-2.0） | ACP JSON-RPC 与 ACPModel 协议类型（仅复制 `Sources/ACPModel` 到 `Vendor/ACPModel`） |
| `apple/swift-collections` | `1.7.8` | vendored `ACPModel` 使用的 `Collections` 模块 |

| Target | 类型 | 依赖 | 职责 |
| --- | --- | --- | --- |
| `PolyGateDomain` | Library | — | 纯领域模型与契约：`GatewayError`、`GatewayConfig`、`GatewayLimits`、`ProtocolFrame`、`InvocationState`、`AgentConfig`、`AgentObservedInfo`、`Permission`、`PermissionModePolicy`、`MCPToolContracts` 等 |
| `PolyGateCore` | Library | `PolyGateDomain` | 用例编排与端口：`InvocationCoordinator`（生命周期、运行、模型切换、权限）、`InvokeAgent` 调用链、`AgentObservationProbeRunner`、`PermissionBroker`、`TokenVault`、`EventBus`、`AgentFileStore`、`Ports` 协议（`AgentSession`、`ModelConfigurableSession`、`ApprovalModeConfigurable` 等） |
| `ACPModel` | Library（vendored，`Vendor/ACPModel/Sources`） | `Collections`（`swift-collections`） | ACP v1 JSON-RPC 与 session 更新 DTO 类型及 Codable 语义；不包含 SDK 的 `Protocol`/`ClientConnection`/`StdioTransport` |
| `PolyGateAdapters` | Library | `PolyGateDomain`、`PolyGateCore`、`ACPModel`、MCP、Hummingbird | 外部适配：ACP 会话与协议帧解析、JSON 配置与 Agent 注册表、MCP Server/工具/入口鉴权、网关宿主与探测、资源库在线抓取与源码构建、系统 Agent 探测 |
| `PolyGateUI` | Library | `PolyGateDomain`、`PolyGateCore` | SwiftUI 界面与状态：`AppModel`、`RootView`、实时管道、Agents、联网资源库、设置、双语本地化、主题、资源包 `AgentIcons` 与 `i18n` |
| `PolyGate` | Executable（`Sources/PolyGateApp`） | `PolyGateDomain`、`PolyGateCore`、`PolyGateAdapters`、`PolyGateUI` | `@main` 应用入口、`AppDelegate`、`AppContainer` 组合根与运行期装配 |
| `PolyGateTestSupport` | Library | `PolyGateDomain`、`PolyGateCore` | 共享测试替身与工具 |
| `PolyGateDomainTests` | Test | `PolyGateDomain` | 错误码、调用状态机 |
| `PolyGateCoreTests` | Test | `PolyGateDomain`、`PolyGateCore`、`PolyGateTestSupport` | 协调器取消竞态、调用链、模型切换、权限与手动审批模式 |
| `PolyGateAdaptersTests` | Test | `PolyGateDomain`、`PolyGateCore`、`PolyGateAdapters`、`PolyGateTestSupport` | ACP 解析与传输、真实 Agent 集成、MCP 协议与 Server、配置与注册表 |
| `PolyGateUITests` | Test | `PolyGateDomain`、`PolyGateCore`、`PolyGateAdapters`、`PolyGateUI`、`PolyGateTestSupport` | 国际化文案完整性、资源库目录与在线同步、管道/原型视图模型、源码构建与探测 |
| `PolyGateE2ETests` | Test | `PolyGateDomain`、`PolyGateCore`、`PolyGateAdapters`、`PolyGateTestSupport`、MCP | 网关端到端流程 |

> 所有应用目标统一开启 Swift 前沿编译参数 `-Xfrontend -disable-dynamic-actor-isolation`，规避 Swift 6 下已知的 SwiftUI 动态 actor 隔离崩溃问题（Apple Developer Forums 802729；见 `Package.swift` 注释）。

### 目录树

```text
PolyGate/
├── Package.swift                  # SwiftPM 清单：目标、依赖、资源与编译参数
├── Package.resolved               # 依赖精确锁定（提交到仓库）
├── README.md                      # 简体中文说明（默认）
├── README.en.md                   # English documentation
├── LICENSE                        # MIT
├── .gitignore
├── install.sh                     # curl 一键安装脚本（从 GitHub Release 下载 zip 安装）
├── .github/
│   └── workflows/
│       ├── ci.yml                 # 构建、测试、通用 app/pkg 打包与构建产物上传
│       └── release.yml            # 推送 v* tag 自动打包并发布 GitHub Release
├── scripts/
│   └── package-app.sh             # arm64 + x86_64 通用 .app、zip 与 .pkg 安装包打包脚本
├── Support/
│   └── Info.plist                 # 应用 Bundle 元信息（dev.polygate.app / 0.1.3 / macOS 14+）
├── Vendor/
│   └── ACPModel/                  # vendored aptove/swift-sdk v0.2.5 ACPModel（Apache-2.0，含 UPSTREAM.md 与 LICENSE）
├── docs/
│   ├── diagrams/                  # README 架构图与时序图（PNG 截图与 src/*.mmd 源码）
│   └── screenshots/               # README 页面截图（1600×1003 PNG）
├── Sources/
│   ├── PolyGateApp/               # 可执行入口与组合根
│   │   ├── PolyGateApp.swift      # @main、窗口配置（1180×760，最小 1040×680）、AppDelegate
│   │   ├── AppContainer.swift     # 配置→注册表→服务→协调器→MCP→网关→AppModel 装配
│   │   └── MenuBarController.swift # 菜单栏仅图标状态项、悬停/点击居中无标题栏拓扑面板与主窗口置前
│   ├── PolyGateDomain/            # 纯领域层，无外部依赖
│   │   ├── Agent/                 # AgentConfig、AgentCommandIdentity、AgentObservedInfo、AgentProtocol、AgentVersion、SubagentProtocol
│   │   ├── Gateway/               # GatewayError、GatewayConfig、GatewayLimits、CallerContext、MCPToolContracts、ProtocolFrame
│   │   ├── Invocation/            # InvocationSnapshot、InvocationState、PipelineEvent、PrecheckReport、OutputBuffer、SessionItem
│   │   ├── Permission/            # Permission、PermissionModePolicy、ApprovalMode
│   │   ├── Token/                 # TokenAuditRecord、ContextUsageSnapshot
│   │   └── Update/                # AppVersion（x.y.z 解析与比较）
│   ├── PolyGateCore/              # 用例编排与端口抽象
│   │   ├── Invocation/            # InvocationCoordinator(+Run/+Lifecycle/+ModelSwitch/+Permissions)、InvokeAgent、端口/运行时/格式化、AgentObservationProbeRunner
│   │   ├── Library/               # LibraryPorts
│   │   ├── Ports/                 # Ports.swift：AgentSession、ModelConfigurableSession、ApprovalModeConfigurable、AgentObservationProbing、ProtocolFrameReporting、AgentRegistry、TokenVaulting、PermissionResolving、GatewayHost 端口
│   │   ├── Services/              # AgentFileStore、EventBus、PermissionBroker、TokenVault
│   │   └── Update/                # AppUpdatePorts（AppUpdateServicing、UpdateRelease、StagedUpdate 等）
│   ├── PolyGateAdapters/          # 外部系统适配与基础设施
│   │   ├── ACP/
│   │   │   ├── Protocol/          # ACPFramingBuffer、ACPModeConfigurationParser、ACPPayloadMapper、ACPSubagentOwnership、ACPWireCodec、ACPProtocolFrameFormatter/Spool
│   │   │   └── Session/           # ACPAgentSession(+Messaging/+Protocol/+Transport)、ACPAgentSessionFactory
│   │   ├── Config/                # AppPaths、AtomicFileStore、ConfigStore、ConfigStoreError、ConfigDirectoryWatcher、JSONAgentRegistry
│   │   ├── Infrastructure/        # SystemAgentProbe、SourceBuildInstaller、LibraryOnlineFetcher、LoginShellPath
│   │   ├── MCP/                   # GatewayHost、MCPServerHost、MCPToolExecutor、MCPTools、IngressAuthenticator、GatewayHTTPProbe、HTTPShim、PortProbe
│   │   ├── Protocol/              # ProtocolFramePayload
│   │   └── Update/                # GitHubReleaseClient、UpdateChecksums、UpdatePackageVerifier、UpdateInstaller、UpdateInstallHelperScript、GitHubAppUpdater、UpdateWorkspace
│   ├── PolyGateUI/                # SwiftUI 桌面界面
│   │   ├── App/                   # State（AppModel+...、PipelineProjection、AppRuntime、UIModels）、Views（RootView、MenuBarTopologyPanel）、Controllers（InvokeFlow、ModelCatalog、Preferences、TokenProbe、UpdateController）
│   │   ├── Agents/                # AgentsScreen、AgentCardView、AgentEditorSheet/State
│   │   ├── Design/                # Theme、Controls、Content（MarkdownLiteView、CodeBlock、SyntaxHighlighting、DiffView）、Permissions/PermissionBox
│   │   ├── Library/               # Catalog（LibraryCatalog/Data）、Models、State（LibraryStore 等）、Views
│   │   ├── Localization/          # PGI18n、PGI18nDynamicRules、ResourceBundle
│   │   ├── Pipeline/
│   │   │   ├── Inspector/         # InvocationInspector、TimelinePane、SessionDerivation、ToolCallCard、ProtocolPane、ContextPane
│   │   │   ├── Screen/            # PipelineScreen、InvokeSheet、SessionFlowView
│   │   │   └── Topology/          # PipelineTopologyView、TopologyGraph/Layout/Nodes/Edges、TopologyGraphCache、TopologyPipModel/Popover/PanelMap/Geometry/Palette/Icons/CanvasSupport
│   │   ├── Settings/              # SettingsScreen
│   │   └── Resources/
│   │       ├── AgentIcons/        # light/ 与 dark/ PNG；ATTRIBUTION.txt（Lobe Icons，MIT）
│   │       └── i18n/              # en.json、zh-CN.json
│   └── ...
└── Tests/
    ├── PolyGateDomainTests/       # InvocationStateMachineTests（错误码与状态机）、AppVersionTests（版本解析与比较）
    ├── PolyGateCoreTests/         # CoordinatorCancellationRaceTests、InvokeAgentChainTests、ModelSelectionTests、PermissionBrokerTests、PermissionFlowTests、PermissionModeTests、RichInvocationTests、SubagentSessionTests
    ├── PolyGateAdaptersTests/     # ACPModeConfigurationTests、ACPWireCodecTests、ACPSubagentTransportTests、ACPTransportTests、MCPServerTests、MCPProtocolFrameTests、ConfigAndRegistryTests、ConfigDirectoryWatcherTests、GitHubReleaseClientTests、UpdateInstallerTests、UpdatePackageVerifierTests
    ├── PolyGateUITests/           # I18nCatalogTests、LibraryCatalogTests、LibraryOnlineSyncTests、PipelineModelTests、SubagentPresentationTests、PrototypeFeatureModelTests、SourceBuildInstallerTests、SystemAgentProbeTests、UpdateControllerTests、TopStatusTopologyTests、TopologyPipModelTests
    ├── PolyGateE2ETests/          # GatewayE2ETests
    └── PolyGateTestSupport/       # SharedTestSupport（假会话、假网关等）
```

### 配置与数据文件

- **`config.json`**：`{ "port": 7432, "ingressToken": "<随机 token>", "limits": { "maxConcurrent": 16, "maxDepth": 4, "invocationTimeoutSeconds": 300, "permissionTimeoutSeconds": 120, "maxPromptBytes": 64000, "maxOutputCharacters": 32000 } }`。端口范围 `1024...65535`，`ingressToken` 非空；`limits` 缺失时回退默认值，并在设置页「可调限额」中直接修改保存。
- **`agents.json`**：`AgentConfig` 数组，每项含 `id`（UUID，创建后不可变）、`name`、`command`、`arguments`、`environment`、`enabled`、`icon`、`libraryId`、`approvalMode`（`manual` 默认 / `agent-default` / `mode:<id>`；非法值解码回退 `manual`，受策略保护的 Agent 通过 MCP 覆盖受策略表约束）。
- 数据目录可通过 `POLYGATE_DATA_DIR` 覆盖；写入采用临时文件 + 原子替换，并回读校验；每次成功写入或加载合法内容后同目录保存 `<name>.last-good`（0600）。`ConfigDirectoryWatcher` 300 ms 防抖校验并热加载外部修改，非法内容会被拒绝并保留当前配置与磁盘现状，不自动恢复；仅进程启动阶段遇到损坏的 `config.json`/`agents.json` 且 last-good 有效时，才会将损坏文件备份为 `<name>.corrupt-<timestamp>`、用 last-good 原子恢复主文件并继续启动。last-good 缺失/无效或 I/O/权限错误仍显示致命横幅、不覆盖原文件。调用进行中时 `config.json` 变更延迟应用，随后重建运行时并保留网关运行状态。
- 联网资源库目录快照包含 31 项：18 个 ACP Agent、8 个 MCP Server、5 篇文档；Agent 图标来自 [Lobe Icons](https://github.com/lobehub/lobe-icons)（MIT），详见 `Sources/PolyGateUI/Resources/AgentIcons/ATTRIBUTION.txt`。
- **`updates/`**：`staging/v<version>/` 暂存下载包与解压应用，`install-helper-<UUID>.sh`、`install.log`、`install-result.txt` 与 `startup-confirmed.txt` 由辅助安装脚本创建；新应用启动并完成初始化后写入 `startup-confirmed.txt`（内容 `<version>\n`，权限 0600），脚本最长等待 60 秒确认后才判定成功并清理旧应用备份；未确认、新进程提前退出或 30 秒内从未观察到进程时，脚本终止本次启动的新进程、恢复并重新启动旧应用，分别写回 `startup-failed` 或 `launch-failed`。`install-result.txt` 记录上次安装结果，成功由新版本读取后删除；失败保留以抑制同一版本的自动重试，手动检查更新会清除失败标记后重试。

## 测试

测试目标覆盖领域状态机、调用协调、权限/审批模式、ACP/MCP 协议、配置存储、UI 目录与网关端到端流程。

```bash
# 全部测试（真实 Agent 集成用例默认跳过）
swift test

# 关键子集
swift test --filter SensitiveTextTests
swift test --filter GatewayErrorTests
swift test --filter ACPModeConfigurationTests
swift test --filter PermissionModeTests
swift test --filter ModelSelectionTests
swift test --filter PermissionFlowTests
swift test --filter I18nCatalogTests
swift test --filter ACPWireCodecTests
swift test --filter ACPSubagentTransportTests
swift test --filter SubagentSessionTests
swift test --filter SubagentPresentationTests
swift test --filter AppVersionTests
swift test --filter UpdateStartupConfirmationTests
swift test --filter UpdateControllerTests
swift test --filter GitHubReleaseClientTests
swift test --filter UpdatePackageVerifierTests
swift test --filter UpdateInstallerTests

# 真实 claude-agent-acp 集成测试（需本机已安装 claude-agent-acp）
POLYGATE_RUN_REAL_AGENT_TESTS=1 swift test --filter ACPTransportTests/testRealAgentManualApprovalModeSelection
```

- 真实 Agent 集成测试要求设置 `POLYGATE_RUN_REAL_AGENT_TESTS=1` 且 PATH 中可找到 `claude-agent-acp`；否则以 `XCTSkip` 跳过并在输出中说明原因。
- `PermissionModeTests` 验证：Claude Agent 调用在 `session/prompt` 前先切换手动审批模式并记录时间线；缺少能力或切换失败时以 `PERMISSION_MODE_UNAVAILABLE` 在 prompt 前失败；`agent-default` 不发送切换请求并记录沿用时间线；自定义 `mode:<id>` 切换并发布自定义时间线；单次调用的 `approval_mode` 覆盖 Agent 配置；非策略 Agent 在 `manual` 下不触发切换。
- `PermissionFlowTests` 验证权限请求/响应、超时、取消与并发等待不回退。
- `ConfigDirectoryWatcherTests` 验证 300 ms 防抖、外部配置/Agents 热加载、非法修改拒绝保留当前配置、损坏文件备份回退与原子写入回读。
- `ACPTransportTests/testRealAgentManualApprovalModeSelection` 验证真实协议帧包含 `session/set_config_option`、`configId == "mode"`、`value == "default"`，并观测 `currentMode == "default"`。
- `ACPWireCodecTests` 与 `ACPSubagentTransportTests`（配合 `Fixtures/acp_subagent_fixture.py`）验证 ACPModel 出站编码、严格入站错误映射、`subagent_update` / `session_message` patch 语义与子代理定向取消。
- `SubagentSessionTests` 验证根/子代理流隔离、子代理记录更新、子代理权限定向取消与终态清理；`SubagentPresentationTests` 覆盖子代理树、终态断开/状态未确认展示与取消可用条件。
- `AppVersionTests` 验证 `v0.10.0 > v0.9.9`、`v1.2.3 == 1.2.3` 以及缺段、预发布与非数字输入被拒绝。
- `UpdateControllerTests` 覆盖手动/自动检查、下载校验暂存、空闲闸门等待、安装重启、失败结果抑制与手动重试、关闭自动更新取消自动检查、启动读取成功/失败结果及不支持位置状态。
- `GitHubReleaseClientTests`、`UpdatePackageVerifierTests` 与 `UpdateInstallerTests` 覆盖 Release 元数据/资产校验、`SHA256SUMS.txt` 解析、版本/架构/签名校验与安装结果文件解析清理。
- Web 站点验证在 `PolyGateWeb/` 中执行 `make test`（`vue-tsc --noEmit` 与 Vitest）与 `make e2e`（构建后 Playwright 检查首页、文档、配置、发布、更新记录五个路由的预渲染、CSP、无障碍与移动端导航）。

## 贡献

欢迎提交 Issue 与 Pull Request：

1. Fork 本仓库并创建特性分支（如 `feat/manual-approval-mode`）。
2. 保持目标分层边界：领域层不依赖框架；外部系统细节放在 `PolyGateAdapters`；界面状态集中在 `PolyGateUI/App/State`。
3. 新增或修改行为时补充对应测试，并确保 `swift build` 与此前受影响的测试通过。
4. 提交前清理构建产物与个人/Agent 生成的本地配置（`.gitignore` 已覆盖 `.build/`、`dist/`、`.DS_Store`、`.claude/`、`.codex/`、`.cursor/`、`.omp/`、`AGENTS.md`、`CLAUDE.md` 等）。
5. PR 描述中说明变更动机、用户可见行为、验证命令与结果。

## 致谢

- [Model Context Protocol Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)
- [Hummingbird](https://github.com/hummingbird-project/hummingbird)
- [Aptove Swift SDK](https://github.com/aptove/swift-sdk)（`ACPModel` 协议类型，Apache-2.0，vendored 于 `Vendor/ACPModel`）
- [Lobe Icons](https://github.com/lobehub/lobe-icons)（Agent 图标）
- 各 ACP Agent 与 MCP Server 的上游维护者

## License

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

本项目以 [MIT License](LICENSE) 开源。
