<div align="center">

# PolyGate

**A local Agent gateway: safely expose local ACP Agents as MCP tools while keeping human approval for every permission request**

[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-000000?logo=apple&logoColor=white)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-6.1-orange?logo=swift&logoColor=white)](#requirements)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![MCP](https://img.shields.io/badge/MCP-Streamable%20HTTP-6f42c1)](#mcp-interface)
[![ACP](https://img.shields.io/badge/ACP-Agent%20Client%20Protocol-0a84ff)](#permission-approval-modes)
[![CI](https://github.com/2373434278/PolyGate/actions/workflows/ci.yml/badge.svg)](https://github.com/2373434278/PolyGate/actions/workflows/ci.yml)

[简体中文](README.md) | English

[Features](#features) · [Screenshots](#screenshots) · [Architecture and Flow](#architecture-and-flow) · [Quick Start](#quick-start) · [One-line Install](#one-line-install-recommended) · [CI and Releases](#ci-and-releases) · [Package Structure](#package-and-project-structure) · [Testing](#testing) · [Contributing](#contributing)

</div>

PolyGate is a native macOS SwiftUI app and a local Agent-to-Agent gateway. External MCP clients (Claude Code, Codex, Cursor, and others) connect to PolyGate through a local Streamable HTTP endpoint, discover local ACP Agents with `polygate_list_agents`, and invoke them with `polygate_call_agent`. PolyGate launches ACP subprocesses, orchestrates the invocation chain, forwards permission approval requests, injects invocation-scoped short-lived credentials, and projects every invocation into the live pipeline UI.

The gateway listens on `127.0.0.1` only, and every request must carry an `ingressToken`. Each nested invocation receives a short-lived token bound to its call tree, revoked immediately when the invocation reaches a terminal state. ACP Agents that support manual approval mode (such as Claude Agent) are explicitly switched to manual mode before `session/prompt` (for example, Claude's `default` / Manual). Permission requests appear as approval cards and are **never auto-approved**.

## Screenshots

> Screenshots were captured on macOS in dark mode with the Simplified Chinese UI, app version `0.1.0`.

### Live Pipeline: timeline of a completed invocation

The topology shows `External MCP client → PolyGate → Claude Agent`, and the timeline on the right explicitly shows `权限模式：mode = default（手动审批）` before `session/prompt`:

![Live pipeline and timeline](docs/screenshots/pipeline.png)

### Manual permission approval

After the Agent sends `session/request_permission`, PolyGate shows an `Agent 请求授权` card in the workbench. The user chooses `Yes`, `Yes, and don't ask again...`, or `No` for each request. The choice is returned verbatim as `selected(optionId)`; a timeout or cancellation never approves the request:

![Waiting for manual permission approval](docs/screenshots/permission.png)

### Invoke sheet and real precheck

Preview the invocation path and deterministic precheck result before confirming; the real ACP subprocess starts only after confirmation:

![Invoke sheet and precheck](docs/screenshots/invoke-sheet.png)

### Online library

22 built-in resources (9 ACP Agents, 8 MCP Servers, 5 documents), with online sync, search, and source-build installation:

![Online library](docs/screenshots/library.png)

### Agents

Register local ACP Agent commands, probe capabilities and models, edit icons and enablement state:

![Agents screen](docs/screenshots/agents.png)

### Settings

Gateway start/stop, port, endpoint and credentials, one-click-copy MCP config JSON, short-lived token audit, limits, and data-file information:

![Settings screen](docs/screenshots/settings.png)

## Features

- **MCP gateway**: Built-in Streamable HTTP MCP Server exposing `polygate_list_agents` and `polygate_call_agent`. Listens on `127.0.0.1` only and validates the Bearer `ingressToken` at the ingress.
- **ACP Agent orchestration**: Register any local ACP Agent command (Claude Agent, Codex, Gemini CLI, goose, etc.) and drive `initialize`, `session/new`, and `session/prompt` over stdio JSON-RPC.
- **Manual permission approval**: For Agents covered by the policy table, PolyGate forces manual approval mode after `session/new` and before model configuration and `session/prompt`. `session/request_permission` becomes an approval card; `selected(optionId)` is returned verbatim, and timeouts cancel the invocation.
- **Invocation safety chain**: `TargetValidation → RecursionGuard → ConcurrencyGate → Execute`. Rejects self-calls, recursion cycles, and calls beyond `maxDepth`; returns `BUSY` when `maxConcurrent` is reached (no queueing).
- **Credential isolation**: `TokenVault` manages short-lived invocation credentials. Every invocation gets a random 32-byte token injected into that session's `mcpServers` config so the child Agent can call back into PolyGate for nested invocations; the token is revoked on terminal state. Settings exposes audit records and token verification.
- **Observable pipeline**: Topology graph/invocation list, invocation sessions, timeline, tool-call cards, ACP protocol-frame inspector, context usage, and permission-request progress.
- **Agents management**: Add, edit, and delete local Agents; probe versions, capabilities, and model lists; run `发起调用测试`; lock command editing and deletion while invocations are active.
- **Online library**: Built-in catalog of 9 ACP Agents, 8 MCP Servers, and 5 documents with online sync, online configuration, and source-build installation flows.
- **Desktop experience**: Single-window SwiftUI workbench, Simplified Chinese / English UI, auto / light / dark appearance, collapsible sidebar.

## Architecture and Flow

### System architecture

```mermaid
flowchart LR
    Client["External MCP client<br/>Claude Code / Codex / Cursor, etc."]
    subgraph App["PolyGate (native macOS app)"]
        UI["SwiftUI workbench<br/>Pipeline / Agents / Library / Settings"]
        GW["GatewayHost<br/>Hummingbird · 127.0.0.1:7432"]
        AUTH["IngressAuthenticator<br/>Bearer ingressToken"]
        MCP["MCPServerHost + MCPTools<br/>polygate_list_agents<br/>polygate_call_agent"]
        CHAIN["InvokeAgent chain<br/>TargetValidation → RecursionGuard → ConcurrencyGate → Execute"]
        COORD["InvocationCoordinator<br/>sessions / permissions / timeout / cancellation / events"]
        BROKER["PermissionBroker"]
        VAULT["TokenVault"]
        FACTORY["ACPAgentSessionFactory"]
        STORES["ConfigStore + JSONAgentRegistry"]
    end
    subgraph Child["Local ACP Agent subprocess"]
        AGENT["claude-agent-acp / codex-acp / gemini / ..."]
    end

    Client -->|"Streamable HTTP + Bearer"| GW --> AUTH --> MCP --> CHAIN --> COORD --> FACTORY -->|"stdio JSON-RPC (ACP)"| AGENT
    COORD <-->|"permission request / response"| BROKER
    BROKER <-->|"approval card / selected(optionId)"| UI
    UI <-->|"state projection / actions"| COORD
    UI --- STORES
    COORD --> VAULT
    VAULT -.->|"short-lived token injected into session MCP config"| FACTORY
    AGENT -->|"callback to /mcp (short-lived Bearer token)"| GW
```

The composition root for ingress wiring lives in `Sources/PolyGateApp/AppContainer.swift`: `ConfigStore → JSONAgentRegistry → TokenVault / EventBus / PermissionBroker / GatewayEndpoint / ACPAgentSessionFactory / InvocationCoordinator / InvokeAgent / MCPServerHost / IngressAuthenticator / GatewayHost → AppRuntime → AppModel`.

### Sequence of one invocation (with manual permission approval)

```mermaid
sequenceDiagram
    autonumber
    participant Client as External MCP client
    participant GW as GatewayHost / IngressAuthenticator
    participant Chain as InvokeAgent chain
    participant Coord as InvocationCoordinator
    participant Agent as ACP Agent subprocess
    participant UI as PolyGate workbench

    Client->>GW: POST /mcp (Bearer ingressToken) tools/call polygate_call_agent
    GW->>Chain: Authenticated; parse MCP tool arguments
    Chain->>Chain: TargetValidation → RecursionGuard → ConcurrencyGate
    Chain->>Coord: start(InvokeAgentCommand)
    Coord->>Agent: initialize
    Coord->>Agent: session/new (cwd, inject session-scoped short-lived MCP token)
    Coord->>Agent: session/set_config_option (configId=mode, value=manual approval mode)
    Note over Coord,Agent: If a policy Agent requires manual approval and switching fails, return PERMISSION_MODE_UNAVAILABLE before prompt
    Coord->>UI: Timeline: 权限模式：mode = default（手动审批）
    opt Caller specified a model
        Coord->>Agent: session/set_config_option (model config)
    end
    Coord->>Agent: session/prompt
    Agent-->>Coord: session/request_permission (toolCall + options)
    Coord->>UI: Permission request card (waiting for user choice)
    UI->>Coord: PermissionBroker returns selected(optionId)
    Coord->>Agent: Permission response selected(optionId)
    Agent-->>Coord: Output and final response
    Coord->>Coord: Terminal cleanup and revoke short-lived token
    Coord-->>Client: polygate_call_agent returns final text
```

### Invocation states and cancellation

- The main flow order is fixed: `session/new` → permission mode switch → explicit model configuration (if any) → `.prompting` → `session/prompt` → terminal state.
- Permission requests are accepted only in `prompting` / `waitingForPermission` states. Duplicate IDs, terminal states, cancelling invocations, or mismatched states are rejected or answered with cancellation.
- If the user clicks cancel or `permissionTimeout` elapses while waiting, PolyGate answers `cancelled` to the Agent and cancels the invocation; it **never automatically selects allow**.
- Active invocations, pending permissions, event history, and short-lived token changes are all projected to the workbench through `EventBus`.

### Permission approval modes

The policy table is defined in `Sources/PolyGateDomain/Permission/PermissionModePolicy.swift` and matches by `libraryId` and executable aliases (such as `claude-agent-acp` and `codex-acp`):

| Agent | Mode (`configId` / mode value) | Policy |
| --- | --- | --- |
| Claude Agent (`acp-claude`) | `mode` / `default` (display name Manual) | Switch to manual approval mode before invocation |
| Gemini CLI (`acp-gemini`) | `mode` / `default` | Switch to manual approval mode before invocation |
| goose (`acp-goose`) | `mode` / `approve` | Switch to manual approval mode before invocation |
| Codex (`acp-codex`) | `mode` / `read-only` | Switch to manual approval mode before invocation; policy records minimum version `2.0.0` |
| Cursor (`acp-cursor`) | `mode` / — | Marked unsupported; no forced switch |
| Amp (`acp-amp`) | `permission` / — | Marked unsupported; no forced switch |
| OpenCode / Cline / OpenCodeReview | — | Marked unsupported; no forced switch |

Implementation notes:

- `ACPAgentSession` parses `configOptions` from the `session/new` response (preferring the select option with `category == "mode"` or `id == "mode"`, flattening grouped options and deduplicating), while remaining compatible with legacy `modes` / `session/set_mode`.
- The manual approval option prefers `id == "default"`, otherwise a display name that equals `Manual` case-insensitively after trimming whitespace.
- When a new session has no `currentValue`, the previous observed mode is not overwritten; runtime `config_option_update` and `current_mode_update` notifications update the observed model.
- If switching fails, the mode is missing, or the session does not implement `PermissionApprovalModeConfigurable`, the invocation fails with `PERMISSION_MODE_UNAVAILABLE` and **never reaches `session/prompt`**.
- After a successful switch, PolyGate publishes the lifecycle timeline entry `权限模式：mode = <id>（手动审批）` and updates `AgentObservedInfo.currentMode` to the actual mode.

## Quick Start

### Requirements

- macOS 14.0 (Sonoma) or later; Apple Silicon and Intel are both supported (Releases provide a universal arm64 + x86_64 binary).
- Xcode 16 or a Swift 6.1 toolchain (`swift --version` should report Swift 6.1+).
- The first build requires network access to resolve SwiftPM dependencies; exact versions are pinned in `Package.resolved`.
- At least one local ACP Agent, such as Claude Agent ACP. The built-in Online Library lists install hints and commands for each Agent; for example, Claude Agent uses the upstream package `@agentclientprotocol/claude-agent-acp` (start it with `npx -y @agentclientprotocol/claude-agent-acp@0.120.1`).

### One-line install (Recommended)

Install the latest GitHub Release (the script resolves the latest release automatically and downloads `PolyGate-<version>-macos-universal.zip`):

```bash
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash

# Pin a version / choose an install directory
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash -s -- --version 0.1.0
POLYGATE_INSTALL_DIR="$HOME/Applications" curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash
```

The script verifies `SHA256SUMS.txt` (when present in the Release) and the app's code signature, installs to `/Applications/PolyGate.app` (falling back to `~/Applications` when needed), and removes the quarantine attribute. Run `install.sh --help` for all options; `POLYGATE_REPO`, `POLYGATE_VERSION`, and `POLYGATE_INSTALL_DIR` override the defaults. Releases are ad-hoc signed and not notarized with an Apple Developer ID; if Gatekeeper blocks a browser download, right-click the app and choose Open, or run `xattr -dr com.apple.quarantine /Applications/PolyGate.app`.

### Build and run from source

```bash
git clone <repository-url> PolyGate
cd PolyGate
swift build
swift run PolyGate
```

You can also run the built executable directly:

```bash
.build/arm64-apple-macosx/debug/PolyGate
```

Release run:

```bash
swift run -c release PolyGate
```

Package a universal `.app` (arm64 + x86_64):

```bash
./scripts/package-app.sh
# Optional: --version 0.1.0 --build 1 --output dist --skip-build
```

The script builds release binaries with `arm64-apple-macosx14.0` and `x86_64-apple-macosx14.0`, merges them into a universal binary with `lipo`, collects SwiftPM resource bundles, writes version metadata from `Support/Info.plist`, and ad-hoc signs the app. Outputs:

- `dist/PolyGate.app`
- `dist/PolyGate-0.1.0-macos-universal.zip`
- `dist/SHA256SUMS.txt`

`dist/` is ignored by `.gitignore`. App metadata lives in `Support/Info.plist` (Bundle ID `dev.polygate.app`, version `0.1.0`, minimum system `14.0`). When running a local source build, the `*.bundle` resource bundles generated by SwiftPM must remain next to the `PolyGate` executable; `package-app.sh` places them under `Contents/Resources` automatically.

### First use

1. Launch PolyGate. The workbench starts the gateway on `127.0.0.1:7432` by default and creates `config.json` (with a random `ingressToken`) in the data directory.
2. Open **Settings**, confirm the gateway is running, and click the copy-MCP-config button to get the complete JSON; you can also copy the endpoint URL and token separately:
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
3. Open **Agents** and confirm the registered local Agent command works (for example, `/opt/homebrew/bin/claude-agent-acp`), or click "Add Agent". Model probing and pre-invocation prechecks validate the command and working directory.
4. Add the MCP config above to an external MCP client (Claude Code, Codex, Cursor, or any client supporting Streamable HTTP). You can then call `polygate_list_agents` and `polygate_call_agent`.
5. In the workbench **Pipeline**, inspect topology, sessions, timeline, and permission cards. In **Settings**, start/stop the gateway, change the port, verify tokens, and inspect the short-lived token audit.

### Data directory and portable runs

- Default data directory: `~/Library/Application Support/PolyGate/`.
- Override it with `POLYGATE_DATA_DIR=/path/to/dir` for testing, demos, or isolated data. For example:
  ```bash
  POLYGATE_DATA_DIR=/tmp/polygate-data swift run PolyGate
  ```
- Directory permissions are `0700` and file permissions are `0600`; `config.json` stores `port` and `ingressToken`, while `agents.json` stores the array of registered Agents.

## CI and Releases

- **CI (`.github/workflows/ci.yml`)**: Runs on pushes to `main`, pull requests, and manual dispatch. A GitHub-hosted `macos-15` runner runs `swift build` and `swift test`, then calls `scripts/package-app.sh` to produce the universal `.app`, verifies both architectures, ad-hoc signature, and SHA-256, and uploads the build artifact (kept for 7 days). The real `claude-agent-acp` integration test stays skipped in CI.
- **Automatic releases (`.github/workflows/release.yml`)**: Runs when a `v*` tag is pushed or manually triggered. It first validates that the tag matches `CFBundleShortVersionString` in `Support/Info.plist` (the tag must be `v<version>`), runs build, tests, and universal packaging, then creates or updates the GitHub Release and uploads `PolyGate-<version>-macos-universal.zip` and `SHA256SUMS.txt` (`CFBundleVersion` uses the GitHub Actions `run_number`). Tags containing `-` (such as `v0.2.0-beta.1`) are marked as prereleases automatically; `install.sh` installs the latest stable Release by default.
- **Publishing a new version**:

  ```bash
  # 1. Update CFBundleShortVersionString in Support/Info.plist (for example, 0.1.0 -> 0.2.0)
  # 2. Commit and push
  git commit -am "release: v0.2.0"
  git push origin main
  # 3. Push the matching tag to trigger the Release workflow
  git tag v0.2.0
  git push origin v0.2.0
  ```

  When the `Release` workflow is triggered manually, it creates or updates the Release for the `v<version>` tag corresponding to the current `Support/Info.plist` version.

## MCP Interface

- **Endpoint**: `http://127.0.0.1:7432/mcp` (port configurable, range `1024...65535`, default `7432`).
- **Protocol**: MCP Streamable HTTP; Server name `PolyGate`, version `0.1.0`.
- **Authentication**: Every request must include `Authorization: Bearer <ingressToken>`; missing or invalid credentials return `401 {"error":"unauthorized"}` without `WWW-Authenticate` (to avoid clients entering OAuth discovery). Other paths return 404.
- **Exposed tools**:

| Tool | Description | Input |
| --- | --- | --- |
| `polygate_list_agents` | Lists enabled Agents visible to the caller (excluding the caller itself, sorted by name/ID); returns a JSON array of objects with `id`, `name`, `model`, and `models` | No parameters; `additionalProperties: false` |
| `polygate_call_agent` | Calls another registered Agent with a text prompt and returns the final response | `agent` (required), `prompt` (required), `cwd` (optional), `model` (optional); `additionalProperties: false` |

Before entering `InvocationCoordinator`, `polygate_call_agent` executes: `TargetValidation` (missing/disabled checks) → `RecursionGuard` (rejects self-calls, cycles, and excessive depth) → `ConcurrencyGate` (returns `BUSY` at capacity, no queueing) → `ExecuteInvocation` (validates the caller, resolves the working directory, starts and awaits the coordinator).

## Permissions and Security Model

- **Loopback binding**: The gateway binds `127.0.0.1` only and does not provide TLS. It is designed for local use and must not be exposed to a LAN or the public internet.
- **Two token layers**:
  - `ingressToken`: Static ingress credential for external MCP clients, stored in local `config.json` and masked by default in the UI.
  - Short-lived invocation token: Minted by `TokenVault` when each session is created (32 random bytes, base64url encoded), bound to `CallerContext(source: .agent, parentInvocationID, depth)`, injected into the ACP session's MCP `headers.Authorization`, and revoked at the invocation's terminal state; audit records are visible in Settings.
- **Human approval**: Supported Agents are forced into manual approval mode; `session/request_permission` is never auto-approved. Timeouts and cancellations cancel the invocation and return `cancelled`.
- **Resource limits** (`GatewayLimits` defaults):

| Setting | Default | Meaning |
| --- | --- | --- |
| `maxConcurrent` | `16` | Maximum concurrent invocations |
| `maxDepth` | `4` | Maximum nested invocation depth |
| `invocationTimeout` | `300s` | Per-invocation timeout |
| `permissionTimeout` | `120s` | Permission request wait timeout |
| `maxPromptBytes` | `64000` | Prompt size limit in bytes |
| `maxOutputCharacters` | `32000` | Output text character limit |
| `eventHistoryLimit` | `500` | Event history limit |
| `finishedRootLimit` | `50` | Retained finished root invocations limit |
| `maxLineBytes` | `4 MiB` | ACP single-line frame limit |
| `stderrRingBytes` | `16 KiB` | stderr ring buffer limit |

### Known limitations

- Only the macOS desktop app and SwiftPM project are provided; no Windows or Linux builds.
- The gateway uses plain HTTP and binds to loopback only; it is not suitable for cross-host access.
- ACP Agents marked unsupported by the policy table are not forced into manual approval mode; their permission behavior depends on the Agent implementation.
- Release builds are ad-hoc signed and are not signed or notarized with an Apple Developer ID; if Gatekeeper warns, allow the app in Privacy & Security or remove the quarantine attribute.
- The real `claude-agent-acp` integration test is skipped by default; set the environment variable and install the executable to run it (see [Testing](#testing)).

## Package and Project Structure

### Swift Package targets

The project is a single Swift Package (`Package.swift`, `swift-tools-version: 6.1`) targeting `macOS 14+`, with the executable product `PolyGate`. Dependencies are pinned exactly:

| Dependency | Version | Purpose |
| --- | --- | --- |
| `modelcontextprotocol/swift-sdk` | `0.12.0` | MCP protocol models and Streamable HTTP server |
| `hummingbird-project/hummingbird` | `2.30.0` | Local HTTP gateway (`GatewayHost`) |

| Target | Type | Dependencies | Responsibility |
| --- | --- | --- | --- |
| `PolyGateDomain` | Library | — | Pure domain models and contracts: `GatewayError`, `GatewayConfig`, `GatewayLimits`, `ProtocolFrame`, `InvocationState`, `AgentConfig`, `AgentObservedInfo`, `Permission`, `PermissionModePolicy`, `MCPToolContracts`, etc. |
| `PolyGateCore` | Library | `PolyGateDomain` | Use-case orchestration and ports: `InvocationCoordinator` (lifecycle, run, model switch, permissions), `InvokeAgent` chain, `AgentObservationProbeRunner`, `PermissionBroker`, `TokenVault`, `EventBus`, `AgentFileStore`, and `Ports` protocols (`AgentSession`, `ModelConfigurableSession`, `PermissionApprovalModeConfigurable`, etc.) |
| `PolyGateAdapters` | Library | `PolyGateDomain`, `PolyGateCore`, MCP, Hummingbird | External adapters: ACP session/protocol-frame parsing, JSON config and Agent registry, MCP server/tools/ingress auth, gateway host and probes, online library fetching and source-build installation, system Agent probing |
| `PolyGateUI` | Library | `PolyGateDomain`, `PolyGateCore` | SwiftUI interface and state: `AppModel`, `RootView`, live pipeline, Agents, online library, settings, bilingual localization, theme, and resource bundles `AgentIcons` and `i18n` |
| `PolyGate` | Executable (`Sources/PolyGateApp`) | `PolyGateDomain`, `PolyGateCore`, `PolyGateAdapters`, `PolyGateUI` | `@main` app entry, `AppDelegate`, `AppContainer` composition root and runtime wiring |
| `PolyGateTestSupport` | Library | `PolyGateDomain`, `PolyGateCore` | Shared test doubles and utilities |
| `PolyGateDomainTests` | Test | `PolyGateDomain` | Error codes and invocation state machine |
| `PolyGateCoreTests` | Test | `PolyGateDomain`, `PolyGateCore`, `PolyGateTestSupport` | Coordinator cancellation races, invocation chain, model selection, permissions, and manual approval mode |
| `PolyGateAdaptersTests` | Test | `PolyGateDomain`, `PolyGateCore`, `PolyGateAdapters`, `PolyGateTestSupport` | ACP parsing/transport, real Agent integration, MCP protocol/server, config and registry |
| `PolyGateUITests` | Test | `PolyGateDomain`, `PolyGateCore`, `PolyGateAdapters`, `PolyGateUI`, `PolyGateTestSupport` | Localization completeness, library catalog and online sync, pipeline/prototype view models, source-build installer and probing |
| `PolyGateE2ETests` | Test | `PolyGateDomain`, `PolyGateCore`, `PolyGateAdapters`, `PolyGateTestSupport`, MCP | End-to-end gateway flows |

> All app targets enable the Swift frontend flag `-Xfrontend -disable-dynamic-actor-isolation` to work around a known SwiftUI dynamic actor-isolation crash under Swift 6 (Apple Developer Forums 802729; see the comment in `Package.swift`).

### Directory tree

```text
PolyGate/
├── Package.swift                  # SwiftPM manifest: targets, dependencies, resources, compiler flags
├── Package.resolved               # Exact dependency pins (committed)
├── README.md                      # Simplified Chinese documentation (default)
├── README.en.md                   # English documentation
├── LICENSE                        # MIT
├── .gitignore
├── install.sh                     # curl one-line installer (installs from GitHub Releases)
├── .github/
│   └── workflows/
│       ├── ci.yml                 # Build, test, universal packaging, artifact upload
│       └── release.yml            # Build and publish GitHub Releases on v* tags
├── scripts/
│   └── package-app.sh             # Universal arm64 + x86_64 PolyGate.app packager
├── Support/
│   └── Info.plist                 # App bundle metadata (dev.polygate.app / 0.1.0 / macOS 14+)
├── docs/
│   └── screenshots/               # README screenshots (1600×1003 PNG)
├── Sources/
│   ├── PolyGateApp/               # Executable entry point and composition root
│   │   ├── PolyGateApp.swift      # @main, window config (1180×760, min 1040×680), AppDelegate
│   │   └── AppContainer.swift     # Config -> registry -> services -> coordinator -> MCP -> gateway -> AppModel wiring
│   ├── PolyGateDomain/            # Pure domain layer, no external dependencies
│   │   ├── Agent/                 # AgentConfig, AgentCommandIdentity, AgentObservedInfo, AgentProtocol, AgentVersion
│   │   ├── Gateway/               # GatewayError, GatewayConfig, GatewayLimits, CallerContext, MCPToolContracts, ProtocolFrame
│   │   ├── Invocation/            # InvocationSnapshot, InvocationState, PipelineEvent, PrecheckReport, OutputBuffer, SessionItem
│   │   ├── Permission/            # Permission, PermissionModePolicy
│   │   └── Token/                 # TokenAuditRecord, ContextUsageSnapshot
│   ├── PolyGateCore/              # Use-case orchestration and port abstractions
│   │   ├── Invocation/            # InvocationCoordinator(+Run/+Lifecycle/+ModelSwitch/+Permissions), InvokeAgent, ports/runtime/formatting, AgentObservationProbeRunner
│   │   ├── Library/               # LibraryPorts
│   │   ├── Ports/                 # Ports.swift: AgentSession, ModelConfigurableSession, PermissionApprovalModeConfigurable, AgentObservationProbing, ProtocolFrameReporting, AgentRegistry, TokenVaulting, PermissionResolving, GatewayHost ports
│   │   └── Services/              # AgentFileStore, EventBus, PermissionBroker, TokenVault
│   ├── PolyGateAdapters/          # External system adapters and infrastructure
│   │   ├── ACP/
│   │   │   ├── Protocol/          # ACPFramingBuffer, ACPModeConfigurationParser, ACPMessageContentParser, ACPProtocolFrameFormatter/Spool, JSONRPCID
│   │   │   └── Session/           # ACPAgentSession(+Messaging/+Protocol/+Transport), ACPAgentSessionFactory
│   │   ├── Config/                # AppPaths, AtomicFileStore, ConfigStore, JSONAgentRegistry
│   │   ├── Infrastructure/        # SystemAgentProbe, SourceBuildInstaller, LibraryOnlineFetcher, LoginShellPath
│   │   ├── MCP/                   # GatewayHost, MCPServerHost, MCPToolExecutor, MCPTools, IngressAuthenticator, GatewayHTTPProbe, HTTPShim, PortProbe
│   │   └── Protocol/              # ProtocolFramePayload
│   ├── PolyGateUI/                # SwiftUI desktop interface
│   │   ├── App/                   # State (AppModel+..., PipelineProjection, AppRuntime, UIModels), Views (RootView), Controllers (InvokeFlow, ModelCatalog, Preferences, TokenProbe)
│   │   ├── Agents/                # AgentsScreen, AgentCardView, AgentEditorSheet/State
│   │   ├── Design/                # Theme, Controls, Content (MarkdownLiteView, CodeBlock, SyntaxHighlighting, DiffView), Permissions/PermissionBox
│   │   ├── Library/               # Catalog (LibraryCatalog/Data), Models, State (LibraryStore, etc.), Views
│   │   ├── Localization/          # PGI18n, PGI18nDynamicRules, ResourceBundle
│   │   ├── Pipeline/
│   │   │   ├── Inspector/         # InvocationInspector, TimelinePane, SessionDerivation, ToolCallCard, ProtocolPane, ContextPane
│   │   │   ├── Screen/            # PipelineScreen, InvokeSheet, SessionFlowView
│   │   │   └── Topology/          # PipelineTopologyView, TopologyGraph/Layout/Nodes/Edges
│   │   ├── Settings/              # SettingsScreen
│   │   └── Resources/
│   │       ├── AgentIcons/        # light/ and dark/ PNGs; ATTRIBUTION.txt (Lobe Icons, MIT)
│   │       └── i18n/              # en.json, zh-CN.json
│   └── ...
└── Tests/
    ├── PolyGateDomainTests/       # InvocationStateMachineTests (error codes and state machine)
    ├── PolyGateCoreTests/         # CoordinatorCancellationRaceTests, InvokeAgentChainTests, ModelSelectionTests, PermissionBrokerTests, PermissionFlowTests, PermissionModeTests, RichInvocationTests
    ├── PolyGateAdaptersTests/     # ACPModeConfigurationTests, ACPTransportTests, MCPServerTests, MCPProtocolFrameTests, ConfigAndRegistryTests
    ├── PolyGateUITests/           # I18nCatalogTests, LibraryCatalogTests, LibraryOnlineSyncTests, PipelineModelTests, PrototypeFeatureModelTests, SourceBuildInstallerTests, SystemAgentProbeTests
    ├── PolyGateE2ETests/          # GatewayE2ETests
    └── PolyGateTestSupport/       # SharedTestSupport (fake sessions, fake gateways, etc.)
```

### Configuration and data files

- **`config.json`**: `{ "port": 7432, "ingressToken": "<random token>" }`. Port range `1024...65535`, `ingressToken` must be non-empty.
- **`agents.json`**: Array of `AgentConfig`, each with `id` (UUID, immutable after creation), `name`, `command`, `arguments`, `environment`, `enabled`, `icon`, and `libraryId`.
- The data directory can be overridden with `POLYGATE_DATA_DIR`; writes use atomic replacement (temporary file + rename).
- The online library catalog snapshot contains 22 entries: 9 ACP Agents, 8 MCP Servers, and 5 documents. Agent icons come from [Lobe Icons](https://github.com/lobehub/lobe-icons) (MIT); see `Sources/PolyGateUI/Resources/AgentIcons/ATTRIBUTION.txt`.

## Testing

Test targets cover the domain state machine, invocation coordination, permissions/approval modes, ACP/MCP protocols, config storage, UI catalogs, and gateway end-to-end flows.

```bash
# Full suite (real Agent integration tests skipped by default)
swift test

# Key subsets
swift test --filter GatewayErrorTests
swift test --filter ACPModeConfigurationTests
swift test --filter PermissionModeTests
swift test --filter ModelSelectionTests
swift test --filter PermissionFlowTests
swift test --filter I18nCatalogTests

# Real claude-agent-acp integration test (requires claude-agent-acp installed locally)
POLYGATE_RUN_REAL_AGENT_TESTS=1 swift test --filter ACPTransportTests/testRealAgentManualApprovalModeSelection
```

- The real Agent integration test requires `POLYGATE_RUN_REAL_AGENT_TESTS=1` and `claude-agent-acp` on `PATH`; otherwise it is skipped with `XCTSkip` and the reason is printed.
- `PermissionModeTests` verify: a Claude Agent invocation switches to manual approval mode before `session/prompt` and records the timeline; missing capability or switching failure fails with `PERMISSION_MODE_UNAVAILABLE` before prompt; non-policy Agents do not trigger a switch.
- `PermissionFlowTests` verify permission request/response, timeout, cancellation, and concurrent waiting without regression.
- `ACPTransportTests/testRealAgentManualApprovalModeSelection` verifies real protocol frames contain `session/set_config_option`, `configId == "mode"`, and `value == "default"`, and observes `currentMode == "default"`.

## Contributing

Issues and Pull Requests are welcome:

1. Fork this repository and create a feature branch (for example, `feat/manual-approval-mode`).
2. Keep target layering boundaries: the domain layer must not depend on frameworks; external system details belong in `PolyGateAdapters`; UI state belongs in `PolyGateUI/App/State`.
3. Add tests for new or changed behavior, and make sure `swift build` and the affected tests pass.
4. Clean build artifacts and personal/Agent-generated local config before committing (`.gitignore` already covers `.build/`, `dist/`, `.DS_Store`, `.claude/`, `.codex/`, `.cursor/`, `.omp/`, `AGENTS.md`, `CLAUDE.md`, etc.).
5. Describe the motivation, user-visible behavior, verification commands, and results in the PR description.

## Acknowledgements

- [Model Context Protocol Swift SDK](https://github.com/modelcontextprotocol/swift-sdk)
- [Hummingbird](https://github.com/hummingbird-project/hummingbird)
- [Lobe Icons](https://github.com/lobehub/lobe-icons) (Agent icons)
- The upstream maintainers of all ACP Agents and MCP Servers

## License

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

This project is open source under the [MIT License](LICENSE).
