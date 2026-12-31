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

[功能特性](#功能特性) · [界面截图](#界面截图) · [架构与流程](#架构与流程) · [快速开始](#快速开始) · [一键安装](#一键安装推荐) · [CI 与发布](#ci-与发布) · [包结构与项目结构](#包结构与项目结构) · [测试](#测试) · [贡献](#贡献)

</div>

PolyGate 是一个 macOS 原生 SwiftUI 应用，也是本机 Agent-to-Agent 网关。外部 MCP 客户端（Claude Code、Codex、Cursor 等）通过本地 Streamable HTTP 端点连接 PolyGate，用 `polygate_list_agents` 发现本机 ACP Agent，用 `polygate_call_agent` 发起调用；PolyGate 负责拉起 ACP 子进程、编排调用链、转发权限审批请求、注入调用级短期凭证并把每次调用投影到实时管道中。

网关只监听 `127.0.0.1`，所有请求必须携带 `ingressToken`；每个嵌套调用都会拿到一把与调用树绑定的短期 token，在终态立即撤销。Claude Agent 等支持手动审批模式的 ACP Agent 会在 `session/prompt` 之前被显式切换到手动模式（如 Claude 的 `default` / Manual），权限请求会以审批卡片呈现，**不会自动放行**。

## 界面截图

> 截图取自 macOS 深色模式、简体中文界面，应用版本 `0.1.0`。

### 实时管道：一次完成调用的时间线

拓扑图展示 `外部 MCP 客户端 → PolyGate → Claude Agent`，右侧时间线明确显示 `权限模式：mode = default（手动审批）` 先于 `session/prompt`：

![实时管道与时间线](docs/screenshots/pipeline.png)

### 手动权限审批

Agent 发出 `session/request_permission` 后，PolyGate 在工作台显示 `Agent 请求授权` 卡片，用户逐次选择 `Yes` / `Yes, and don't ask again...` / `No`。选择结果以 `selected(optionId)` 原样回传；超时或取消调用不会放行请求：

![等待手动权限审批](docs/screenshots/permission.png)

### 发起调用与真实预检

调用前先预览调用链路与固定预检结果，确认后才启动真实 ACP 子进程：

![发起调用与预检](docs/screenshots/invoke-sheet.png)

### 联网资源库

内置 22 项资源（9 个 ACP Agent、8 个 MCP Server、5 篇文档），支持在线同步、搜索与源码构建：

![联网资源库](docs/screenshots/library.png)

### Agents

登记本机 ACP Agent 命令、探测能力与模型、编辑并管理图标与启用状态：

![Agents 页面](docs/screenshots/agents.png)

### 设置

网关启停、端口、入口地址与凭证、可一键复制的 MCP 配置 JSON、短期 Token 审计、限额与数据文件说明：

![设置页面](docs/screenshots/settings.png)

## 功能特性

- **MCP 网关**：内置 Streamable HTTP MCP Server，提供 `polygate_list_agents` 与 `polygate_call_agent`；仅监听 `127.0.0.1`，入口校验 Bearer `ingressToken`。
- **ACP Agent 调度**：支持注册任意本机 ACP Agent 命令（Claude Agent、Codex、Gemini CLI、goose 等），通过 stdio JSON-RPC 驱动 `initialize`、`session/new`、`session/prompt`。
- **手动权限审批**：对策略表内的 Agent，在 `session/new` 之后、模型配置与 `session/prompt` 之前强制切换到手动审批模式；`session/request_permission` 转成审批卡片，`selected(optionId)` 原样回传，超时取消调用。
- **调用安全链**：`TargetValidation → RecursionGuard → ConcurrencyGate → Execute`。拒绝调用自身、循环递归与超过 `maxDepth` 的调用；达到 `maxConcurrent` 时返回 `BUSY`（不排队）。
- **凭证隔离**：`TokenVault` 管理短期调用凭证；每次调用生成 32 字节随机 token 并注入该会话的 `mcpServers` 配置，使子 Agent 能回调 PolyGate 发起嵌套调用，终态自动撤销；设置页提供审计记录与验票。
- **可观测流水线**：拓扑图/调用列表、调用会话、时间线、工具调用卡片、ACP 协议帧检查器、上下文与权限请求进度。
- **Agents 管理**：添加/编辑/删除本机 Agent，探测版本、能力与模型列表，提供 `发起调用测试`；活动调用期间锁定命令编辑与删除。
- **联网资源库**：内置 9 个 ACP Agent、8 个 MCP Server、5 篇文档目录，支持在线同步、在线配置与源码构建安装流程。
- **桌面体验**：SwiftUI 单窗口工作台，简体中文 / English 双语，自动 / 浅色 / 深色外观，可折叠侧栏。

## 架构与流程

### 系统架构

```mermaid
flowchart LR
    Client["外部 MCP 客户端<br/>Claude Code / Codex / Cursor 等"]
    subgraph App["PolyGate（macOS 原生应用）"]
        UI["SwiftUI 工作台<br/>实时管道 / Agents / 资源库 / 设置"]
        GW["GatewayHost<br/>Hummingbird · 127.0.0.1:7432"]
        AUTH["IngressAuthenticator<br/>Bearer ingressToken"]
        MCP["MCPServerHost + MCPTools<br/>polygate_list_agents<br/>polygate_call_agent"]
        CHAIN["InvokeAgent 调用链<br/>TargetValidation → RecursionGuard → ConcurrencyGate → Execute"]
        COORD["InvocationCoordinator<br/>会话 / 权限 / 超时 / 取消 / 事件"]
        BROKER["PermissionBroker"]
        VAULT["TokenVault"]
        FACTORY["ACPAgentSessionFactory"]
        STORES["ConfigStore + JSONAgentRegistry"]
    end
    subgraph Child["本机 ACP Agent 子进程"]
        AGENT["claude-agent-acp / codex-acp / gemini / ..."]
    end

    Client -->|"Streamable HTTP + Bearer"| GW --> AUTH --> MCP --> CHAIN --> COORD --> FACTORY -->|"stdio JSON-RPC（ACP）"| AGENT
    COORD <-->|"权限请求 / 响应"| BROKER
    BROKER <-->|"审批卡片 / selected(optionId)"| UI
    UI <-->|"状态投影 / 操作"| COORD
    UI --- STORES
    COORD --> VAULT
    VAULT -.->|"短期 token 注入会话 MCP 配置"| FACTORY
    AGENT -->|"回调 /mcp（短期 Bearer token）"| GW
```

入口组合根见 `Sources/PolyGateApp/AppContainer.swift`：`ConfigStore → JSONAgentRegistry → TokenVault / EventBus / PermissionBroker / GatewayEndpoint / ACPAgentSessionFactory / InvocationCoordinator / InvokeAgent / MCPServerHost / IngressAuthenticator / GatewayHost → AppRuntime → AppModel`。

### 一次调用的时序（含手动权限审批）

```mermaid
sequenceDiagram
    autonumber
    participant Client as 外部 MCP 客户端
    participant GW as GatewayHost / IngressAuthenticator
    participant Chain as InvokeAgent 调用链
    participant Coord as InvocationCoordinator
    participant Agent as ACP Agent 子进程
    participant UI as PolyGate 工作台

    Client->>GW: POST /mcp（Bearer ingressToken） tools/call polygate_call_agent
    GW->>Chain: 鉴权通过，解析 MCP 工具参数
    Chain->>Chain: TargetValidation → RecursionGuard → ConcurrencyGate
    Chain->>Coord: start(InvokeAgentCommand)
    Coord->>Agent: initialize
    Coord->>Agent: session/new（cwd、注入会话级短期 MCP token）
    Coord->>Agent: session/set_config_option（configId=mode，value=手动审批模式）
    Note over Coord,Agent: 策略要求手动审批的 Agent 切换失败时，在 prompt 前返回 PERMISSION_MODE_UNAVAILABLE
    Coord->>UI: 时间线：权限模式：mode = default（手动审批）
    opt 调用方指定 model
        Coord->>Agent: session/set_config_option（模型配置）
    end
    Coord->>Agent: session/prompt
    Agent-->>Coord: session/request_permission（toolCall + options）
    Coord->>UI: 权限请求卡片（等待用户选择）
    UI->>Coord: PermissionBroker 返回 selected(optionId)
    Coord->>Agent: 权限响应 selected(optionId)
    Agent-->>Coord: 输出与最终响应
    Coord->>Coord: 终态清理并撤销短期 token
    Coord-->>Client: polygate_call_agent 返回最终文本
```

### 调用状态与取消

- 调用主流程顺序固定为：`session/new` → 权限模式切换 → 显式模型配置（如有）→ `.prompting` → `session/prompt` → 终态。
- 请求权限只在 `prompting` / `waitingForPermission` 状态下被接受；重复 ID、终态、取消中或状态不符的请求直接被拒绝/回以取消。
- 权限等待期间用户点击「取消调用」或超过 `permissionTimeout` 时，PolyGate 向 Agent 回 `cancelled` 并取消调用；**不会自动选择允许**。
- 活动调用、待处理权限、事件历史与短期 Token 的变更都会经 `EventBus` 投影到工作台。

### 权限审批模式

策略表定义在 `Sources/PolyGateDomain/Permission/PermissionModePolicy.swift`，按 `libraryId` 以及命令行可执行文件别名（如 `claude-agent-acp`、`codex-acp`）匹配：

| Agent | 模式（`configId` / 模式值） | 策略 |
| --- | --- | --- |
| Claude Agent（`acp-claude`） | `mode` / `default`（显示名 Manual） | 调用前切换到手动审批模式 |
| Gemini CLI（`acp-gemini`） | `mode` / `default` | 调用前切换到手动审批模式 |
| goose（`acp-goose`） | `mode` / `approve` | 调用前切换到手动审批模式 |
| Codex（`acp-codex`） | `mode` / `read-only` | 调用前切换到手动审批模式；策略标注最低版本 `2.0.0` |
| Cursor（`acp-cursor`） | `mode` / — | 策略标记为不支持，不强制切换 |
| Amp（`acp-amp`） | `permission` / — | 策略标记为不支持，不强制切换 |
| OpenCode / Cline / OpenCodeReview | — | 策略标记为不支持，不强制切换 |

实现要点：

- `ACPAgentSession` 解析 `session/new` 响应中的 `configOptions`（优先选择 `category == "mode"` 或 `id` 为 `mode` 的 select 配置，展开分组选项并去重），同时兼容 legacy `modes` / `session/set_mode`。
- 手动审批选项优先匹配 `id == "default"`，否则匹配去除首尾空白后忽略大小写等于 `Manual` 的显示名。
- 新会话没有 `currentValue` 时不会用旧值覆盖已观测模式；运行期间还处理 `config_option_update` 与 `current_mode_update` 通知并更新观测模型。
- 切换失败、缺模式或会话未实现 `PermissionApprovalModeConfigurable` 时，调用以 `PERMISSION_MODE_UNAVAILABLE` 失败，**不会进入 `session/prompt`**。
- 成功切换后发布生命周期时间线 `权限模式：mode = <id>（手动审批）`，工作台 `AgentObservedInfo.currentMode` 同步为实际模式。

## 快速开始

### 环境要求

- macOS 14.0（Sonoma）或更高版本；Apple Silicon 与 Intel 均可（Release 提供 arm64 + x86_64 通用二进制）。
- Xcode 16 或 Swift 6.1 工具链（`swift --version` 应为 Swift 6.1+）。
- 首次构建需联网解析 SwiftPM 依赖；精确版本已在 `Package.resolved` 锁定。
- 至少一个本机 ACP Agent，例如 Claude Agent ACP。仓库内置「联网资源库」列有各 Agent 的安装提示与命令，例如 Claude Agent 对应上游分发包 `@agentclientprotocol/claude-agent-acp`（可用 `npx -y @agentclientprotocol/claude-agent-acp@0.120.1` 启动）。

### 一键安装（推荐）

从 GitHub Release 安装最新版本（脚本自动解析 latest release 并下载 `PolyGate-<version>-macos-universal.zip`）：

```bash
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash

# 指定版本 / 安装目录
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash -s -- --version 0.1.0
POLYGATE_INSTALL_DIR="$HOME/Applications" curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash
```

脚本会校验 `SHA256SUMS.txt`（Release 中存在时）与应用代码签名，安装到 `/Applications/PolyGate.app`（无写权限时回退到 `~/Applications`），并移除隔离属性。`install.sh --help` 列出全部选项；也可用 `POLYGATE_REPO`、`POLYGATE_VERSION`、`POLYGATE_INSTALL_DIR` 覆盖默认值。Release 使用 ad-hoc 签名，未经 Apple Developer ID 公证；如从浏览器下载被 Gatekeeper 拦截，请右键「打开」或执行 `xattr -dr com.apple.quarantine /Applications/PolyGate.app`。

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

打包通用 `.app`（arm64 + x86_64）：

```bash
./scripts/package-app.sh
# 可选参数：--version 0.1.0 --build 1 --output dist --skip-build
```

脚本会分别以 `arm64-apple-macosx14.0` / `x86_64-apple-macosx14.0` 构建 release，用 `lipo` 合并为通用二进制，收集 SwiftPM 生成的 `*.bundle`，写入 `Support/Info.plist` 的版本信息并做 ad-hoc 签名，输出：

- `dist/PolyGate.app`
- `dist/PolyGate-0.1.0-macos-universal.zip`
- `dist/SHA256SUMS.txt`

`dist/` 已被 `.gitignore` 忽略。应用元信息在 `Support/Info.plist`（Bundle ID `dev.polygate.app`，版本 `0.1.0`，最低系统 `14.0`）。本地源码构建的 `PolyGate` 可执行文件旁必须保留 SwiftPM 生成的 `*.bundle` 资源包；`package-app.sh` 会自动把它们放入 `Contents/Resources`。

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
5. 在工作台 **实时管道** 观察拓扑、会话、时间线与权限卡片；在 **设置** 中可启停网关、改端口、验票并查看短期 Token 审计。

### 数据目录与便携运行

- 默认数据目录：`~/Library/Application Support/PolyGate/`。
- 可通过环境变量 `POLYGATE_DATA_DIR=/path/to/dir` 覆盖，用于测试、演示或隔离数据。例如：
  ```bash
  POLYGATE_DATA_DIR=/tmp/polygate-data swift run PolyGate
  ```
- 目录权限为 `0700`，文件权限为 `0600`；`config.json` 保存 `port` 与 `ingressToken`，`agents.json` 保存已登记的 Agent 数组。

## CI 与发布

- **CI（`.github/workflows/ci.yml`）**：在 push 到 `main`、Pull Request 和手动触发时运行，使用 GitHub 托管 `macos-15` runner 执行 `swift build` 与 `swift test`，再调用 `scripts/package-app.sh` 生成通用 `.app`，校验双架构、ad-hoc 签名与 SHA-256 后上传构建产物（保留 7 天）。真实 `claude-agent-acp` 集成测试在 CI 中保持跳过。
- **自动发布（`.github/workflows/release.yml`）**：推送 `v*` tag 或手动触发时运行。先校验 tag 与 `Support/Info.plist` 中 `CFBundleShortVersionString` 一致（tag 必须为 `v<version>`），执行构建、测试与通用打包，然后创建或更新 GitHub Release，上传 `PolyGate-<version>-macos-universal.zip` 与 `SHA256SUMS.txt`（`CFBundleVersion` 使用 GitHub Actions `run_number`）。发布 tag 包含 `-`（如 `v0.2.0-beta.1`）时自动标记为 prerelease；`install.sh` 默认安装最新正式 Release。
- **发布新版本**：

  ```bash
  # 1. 更新 Support/Info.plist 的 CFBundleShortVersionString（例如 0.1.0 → 0.2.0）
  # 2. 提交并推送
  git commit -am "release: v0.2.0"
  git push origin main
  # 3. 推送匹配 tag，触发 Release workflow
  git tag v0.2.0
  git push origin v0.2.0
  ```

  手动触发 `Release` workflow 时使用当前 `Support/Info.plist` 版本创建或更新 `v<version>` tag 对应的 Release。

## MCP 接口

- **端点**：`http://127.0.0.1:7432/mcp`（端口可改，范围 `1024...65535`，默认 `7432`）。
- **协议**：MCP Streamable HTTP，Server 名称 `PolyGate`，版本 `0.1.0`。
- **鉴权**：每个请求必须带 `Authorization: Bearer <ingressToken>`；缺失或无效返回 `401 {"error":"unauthorized"}`，不发送 `WWW-Authenticate`（避免客户端误入 OAuth 发现流程）。其他路径返回 404。
- **暴露工具**：

| 工具 | 描述 | 输入 |
| --- | --- | --- |
| `polygate_list_agents` | 列出调用方可见的已启用 Agent（排除调用方自身，按名称/ID 排序），返回 JSON 数组，元素含 `id`、`name`、`model`、`models` | 无参数；`additionalProperties: false` |
| `polygate_call_agent` | 调用另一个已登记 Agent，传入文本 prompt 并返回最终响应 | `agent`（必填）、`prompt`（必填）、`cwd`（可选）、`model`（可选）；`additionalProperties: false` |

`polygate_call_agent` 在进入 `InvocationCoordinator` 前会顺序执行：`TargetValidation`（不存在/已停用检查）→ `RecursionGuard`（拒绝自调用、调用环与超深度）→ `ConcurrencyGate`（并发满载返回 `BUSY`，不排队）→ `ExecuteInvocation`（校验调用方、解析工作目录、启动并等待调度）。

## 权限与安全模型

- **绑定回环**：网关只绑定 `127.0.0.1`，不提供 TLS；设计目标是本机使用，不应暴露到局域网或公网。
- **两层 Token**：
  - `ingressToken`：外部 MCP 客户端访问 PolyGate 的静态入口凭证，保存在本机 `config.json`，界面默认掩码显示。
  - 短期调用 Token：每次会话创建时由 `TokenVault` 铸造（32 字节随机值，base64url 编码），绑定 `CallerContext(source: .agent, parentInvocationID, depth)`，注入 ACP 会话的 MCP `headers.Authorization`，在调用终态撤销；审计记录可见于设置页。
- **人工审批**：支持的 Agent 强制进入手动审批模式，`session/request_permission` 不自动允许；超时和取消都会取消调用并把结果回传 `cancelled`。
- **资源限额**（`GatewayLimits` 默认值）：

| 配置项 | 默认值 | 含义 |
| --- | --- | --- |
| `maxConcurrent` | `16` | 同时运行的调用上限 |
| `maxDepth` | `4` | 嵌套调用最大深度 |
| `invocationTimeout` | `300s` | 单次调用超时 |
| `permissionTimeout` | `120s` | 权限请求等待超时 |
| `maxPromptBytes` | `64000` | prompt 字节上限 |
| `maxOutputCharacters` | `32000` | 输出文本字符上限 |
| `eventHistoryLimit` | `500` | 事件历史上限 |
| `finishedRootLimit` | `50` | 已结束根调用保留上限 |
| `maxLineBytes` | `4 MiB` | ACP 单行帧上限 |
| `stderrRingBytes` | `16 KiB` | stderr 环形缓冲上限 |

### 已知限制

- 仅提供 macOS 桌面应用与 SwiftPM 工程；不提供 Windows / Linux 版本。
- 网关为明文 HTTP 且仅监听回环地址，不适用于跨主机访问。
- 策略标记为不支持的 ACP Agent 不会被强制切换手动审批模式，其权限行为取决于 Agent 自身实现。
- Release 构建使用 ad-hoc 签名，未进行 Apple Developer ID 签名与公证；如遇 Gatekeeper 提示，需在「隐私与安全性」中允许或移除隔离属性。
- 真实 `claude-agent-acp` 集成测试默认跳过，需显式设置环境变量并安装可执行文件后运行（见[测试](#测试)）。

## 包结构与项目结构

### Swift Package 目标

工程是单一 Swift Package（`Package.swift`，`swift-tools-version: 6.1`），平台 `macOS 14+`，产品为可执行文件 `PolyGate`。依赖精确锁定：

| 依赖 | 版本 | 用途 |
| --- | --- | --- |
| `modelcontextprotocol/swift-sdk` | `0.12.0` | MCP 协议模型与 Streamable HTTP Server |
| `hummingbird-project/hummingbird` | `2.30.0` | 本地 HTTP 网关（`GatewayHost`） |

| Target | 类型 | 依赖 | 职责 |
| --- | --- | --- | --- |
| `PolyGateDomain` | Library | — | 纯领域模型与契约：`GatewayError`、`GatewayConfig`、`GatewayLimits`、`ProtocolFrame`、`InvocationState`、`AgentConfig`、`AgentObservedInfo`、`Permission`、`PermissionModePolicy`、`MCPToolContracts` 等 |
| `PolyGateCore` | Library | `PolyGateDomain` | 用例编排与端口：`InvocationCoordinator`（生命周期、运行、模型切换、权限）、`InvokeAgent` 调用链、`AgentObservationProbeRunner`、`PermissionBroker`、`TokenVault`、`EventBus`、`AgentFileStore`、`Ports` 协议（`AgentSession`、`ModelConfigurableSession`、`PermissionApprovalModeConfigurable` 等） |
| `PolyGateAdapters` | Library | `PolyGateDomain`、`PolyGateCore`、MCP、Hummingbird | 外部适配：ACP 会话与协议帧解析、JSON 配置与 Agent 注册表、MCP Server/工具/入口鉴权、网关宿主与探测、资源库在线抓取与源码构建、系统 Agent 探测 |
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
├── install.sh                     # curl 一键安装脚本（从 GitHub Release 安装）
├── .github/
│   └── workflows/
│       ├── ci.yml                 # 构建、测试、通用打包与构建产物上传
│       └── release.yml            # 推送 v* tag 自动打包并发布 GitHub Release
├── scripts/
│   └── package-app.sh             # arm64 + x86_64 通用 PolyGate.app 打包脚本
├── Support/
│   └── Info.plist                 # 应用 Bundle 元信息（dev.polygate.app / 0.1.0 / macOS 14+）
├── docs/
│   └── screenshots/               # README 页面截图（1600×1003 PNG）
├── Sources/
│   ├── PolyGateApp/               # 可执行入口与组合根
│   │   ├── PolyGateApp.swift      # @main、窗口配置（1180×760，最小 1040×680）、AppDelegate
│   │   └── AppContainer.swift     # 配置→注册表→服务→协调器→MCP→网关→AppModel 装配
│   ├── PolyGateDomain/            # 纯领域层，无外部依赖
│   │   ├── Agent/                 # AgentConfig、AgentCommandIdentity、AgentObservedInfo、AgentProtocol、AgentVersion
│   │   ├── Gateway/               # GatewayError、GatewayConfig、GatewayLimits、CallerContext、MCPToolContracts、ProtocolFrame
│   │   ├── Invocation/            # InvocationSnapshot、InvocationState、PipelineEvent、PrecheckReport、OutputBuffer、SessionItem
│   │   ├── Permission/            # Permission、PermissionModePolicy
│   │   └── Token/                 # TokenAuditRecord、ContextUsageSnapshot
│   ├── PolyGateCore/              # 用例编排与端口抽象
│   │   ├── Invocation/            # InvocationCoordinator(+Run/+Lifecycle/+ModelSwitch/+Permissions)、InvokeAgent、端口/运行时/格式化、AgentObservationProbeRunner
│   │   ├── Library/               # LibraryPorts
│   │   ├── Ports/                 # Ports.swift：AgentSession、ModelConfigurableSession、PermissionApprovalModeConfigurable、AgentObservationProbing、ProtocolFrameReporting、AgentRegistry、TokenVaulting、PermissionResolving、GatewayHost 端口
│   │   └── Services/              # AgentFileStore、EventBus、PermissionBroker、TokenVault
│   ├── PolyGateAdapters/          # 外部系统适配与基础设施
│   │   ├── ACP/
│   │   │   ├── Protocol/          # ACPFramingBuffer、ACPModeConfigurationParser、ACPMessageContentParser、ACPProtocolFrameFormatter/Spool、JSONRPCID
│   │   │   └── Session/           # ACPAgentSession(+Messaging/+Protocol/+Transport)、ACPAgentSessionFactory
│   │   ├── Config/                # AppPaths、AtomicFileStore、ConfigStore、JSONAgentRegistry
│   │   ├── Infrastructure/        # SystemAgentProbe、SourceBuildInstaller、LibraryOnlineFetcher、LoginShellPath
│   │   ├── MCP/                   # GatewayHost、MCPServerHost、MCPToolExecutor、MCPTools、IngressAuthenticator、GatewayHTTPProbe、HTTPShim、PortProbe
│   │   └── Protocol/              # ProtocolFramePayload
│   ├── PolyGateUI/                # SwiftUI 桌面界面
│   │   ├── App/                   # State（AppModel+...、PipelineProjection、AppRuntime、UIModels）、Views（RootView）、Controllers（InvokeFlow、ModelCatalog、Preferences、TokenProbe）
│   │   ├── Agents/                # AgentsScreen、AgentCardView、AgentEditorSheet/State
│   │   ├── Design/                # Theme、Controls、Content（MarkdownLiteView、CodeBlock、SyntaxHighlighting、DiffView）、Permissions/PermissionBox
│   │   ├── Library/               # Catalog（LibraryCatalog/Data）、Models、State（LibraryStore 等）、Views
│   │   ├── Localization/          # PGI18n、PGI18nDynamicRules、ResourceBundle
│   │   ├── Pipeline/
│   │   │   ├── Inspector/         # InvocationInspector、TimelinePane、SessionDerivation、ToolCallCard、ProtocolPane、ContextPane
│   │   │   ├── Screen/            # PipelineScreen、InvokeSheet、SessionFlowView
│   │   │   └── Topology/          # PipelineTopologyView、TopologyGraph/Layout/Nodes/Edges
│   │   ├── Settings/              # SettingsScreen
│   │   └── Resources/
│   │       ├── AgentIcons/        # light/ 与 dark/ PNG；ATTRIBUTION.txt（Lobe Icons，MIT）
│   │       └── i18n/              # en.json、zh-CN.json
│   └── ...
└── Tests/
    ├── PolyGateDomainTests/       # InvocationStateMachineTests（错误码与状态机）
    ├── PolyGateCoreTests/         # CoordinatorCancellationRaceTests、InvokeAgentChainTests、ModelSelectionTests、PermissionBrokerTests、PermissionFlowTests、PermissionModeTests、RichInvocationTests
    ├── PolyGateAdaptersTests/     # ACPModeConfigurationTests、ACPTransportTests、MCPServerTests、MCPProtocolFrameTests、ConfigAndRegistryTests
    ├── PolyGateUITests/           # I18nCatalogTests、LibraryCatalogTests、LibraryOnlineSyncTests、PipelineModelTests、PrototypeFeatureModelTests、SourceBuildInstallerTests、SystemAgentProbeTests
    ├── PolyGateE2ETests/          # GatewayE2ETests
    └── PolyGateTestSupport/       # SharedTestSupport（假会话、假网关等）
```

### 配置与数据文件

- **`config.json`**：`{ "port": 7432, "ingressToken": "<随机 token>" }`。端口范围 `1024...65535`，`ingressToken` 非空。
- **`agents.json`**：`AgentConfig` 数组，每项含 `id`（UUID，创建后不可变）、`name`、`command`、`arguments`、`environment`、`enabled`、`icon`、`libraryId`。
- 数据目录可通过 `POLYGATE_DATA_DIR` 覆盖；写入采用原子替换（临时文件 + rename）。
- 联网资源库目录快照包含 22 项：9 个 ACP Agent、8 个 MCP Server、5 篇文档；Agent 图标来自 [Lobe Icons](https://github.com/lobehub/lobe-icons)（MIT），详见 `Sources/PolyGateUI/Resources/AgentIcons/ATTRIBUTION.txt`。

## 测试

测试目标覆盖领域状态机、调用协调、权限/审批模式、ACP/MCP 协议、配置存储、UI 目录与网关端到端流程。

```bash
# 全部测试（真实 Agent 集成用例默认跳过）
swift test

# 关键子集
swift test --filter GatewayErrorTests
swift test --filter ACPModeConfigurationTests
swift test --filter PermissionModeTests
swift test --filter ModelSelectionTests
swift test --filter PermissionFlowTests
swift test --filter I18nCatalogTests

# 真实 claude-agent-acp 集成测试（需本机已安装 claude-agent-acp）
POLYGATE_RUN_REAL_AGENT_TESTS=1 swift test --filter ACPTransportTests/testRealAgentManualApprovalModeSelection
```

- 真实 Agent 集成测试要求设置 `POLYGATE_RUN_REAL_AGENT_TESTS=1` 且 PATH 中可找到 `claude-agent-acp`；否则以 `XCTSkip` 跳过并在输出中说明原因。
- `PermissionModeTests` 验证：Claude Agent 调用在 `session/prompt` 前先切换手动审批模式并记录时间线；缺少能力或切换失败时以 `PERMISSION_MODE_UNAVAILABLE` 在 prompt 前失败；非策略 Agent 不触发切换。
- `PermissionFlowTests` 验证权限请求/响应、超时、取消与并发等待不回退。
- `ACPTransportTests/testRealAgentManualApprovalModeSelection` 验证真实协议帧包含 `session/set_config_option`、`configId == "mode"`、`value == "default"`，并观测 `currentMode == "default"`。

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
- [Lobe Icons](https://github.com/lobehub/lobe-icons)（Agent 图标）
- 各 ACP Agent 与 MCP Server 的上游维护者

## License

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

本项目以 [MIT License](LICENSE) 开源。
