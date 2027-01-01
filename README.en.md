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

[Features](#features) · [Screenshots](#screenshots) · [Architecture and Flow](#architecture-and-flow) · [Quick Start](#quick-start) · [Installer Package](#installer-package-recommended) · [One-line Install](#one-line-install-curl) · [Application Updates](#application-updates) · [Version History](#version-history) · [CI and Releases](#ci-and-releases) · [Package Structure](#package-and-project-structure) · [Testing](#testing) · [Contributing](#contributing)

</div>

PolyGate is a native macOS SwiftUI app and a local Agent-to-Agent gateway. External MCP clients (Claude Code, Codex, Cursor, and others) connect to PolyGate through a local Streamable HTTP endpoint, discover local ACP Agents with `polygate_list_agents`, and invoke them with `polygate_call_agent`. PolyGate launches ACP subprocesses, orchestrates the invocation chain, forwards permission approval requests, injects invocation-scoped short-lived credentials, and projects every invocation into the live pipeline UI.

The gateway listens on `127.0.0.1` only, and every request must carry an `ingressToken`. Each nested invocation receives a short-lived token bound to its call tree, revoked immediately when the invocation reaches a terminal state. Each Agent's approval mode is configurable through `approvalMode` in `agents.json` (default `manual`: policy-table Agents such as Claude Agent are switched to manual mode before `session/prompt`, for example Claude's `default` / Manual; you can also explicitly select `agent-default` or `mode:<id>`), and every call can override it with the MCP argument `approval_mode` or in the invoke sheet. Permission requests appear as approval cards and are **never auto-approved** under any mode.

## Screenshots

> App screenshots use macOS dark mode with the Simplified Chinese UI on app version `0.1.3`; website screenshots show the prerendered `PolyGateWeb` site (v0.1.3).

### Live Pipeline: topology and call inspector

The topology colors callers and numbers invocation order to show the full `External MCP client → PolyGate → Claude Agent` chain; the call inspector on the right shows model `default`, timeline events, and the `end_turn` stop reason:

![Live pipeline and timeline](docs/screenshots/pipeline.png)

### Manual permission approval

After the Agent sends `session/request_permission`, the workbench shows the `Agent 请求授权` card in both topology and call inspector; the example options returned by the ACP session are `允许本次` / `始终允许` / `拒绝`. The choice is returned verbatim as `selected(optionId)`; a timeout or cancellation always resolves as `cancelled` and never auto-approves:

![Waiting for manual permission approval](docs/screenshots/permission.png)

### Invoke sheet and real precheck

The invoke sheet selects the target Agent and model, optionally overrides the approval mode per call, and previews the invocation chain and deterministic precheck in real time; the real ACP subprocess starts only after a passing precheck and confirmation:

![Invoke sheet and precheck](docs/screenshots/invoke-sheet.png)

### Online library

23 built-in resources (10 ACP Agents, 8 MCP Servers, 5 documents), with online sync, search, and source-build installation:

![Online library](docs/screenshots/library.png)

### Agents

Register local ACP Agent commands, probe capabilities and models, edit icons and enablement state:

![Agents screen](docs/screenshots/agents.png)

### Settings

Gateway start/stop, port, endpoint and credentials, one-click-copy MCP config JSON, and short-lived token lifecycle information:

![Settings screen](docs/screenshots/settings.png)

### Website and docs (PolyGateWeb)

`PolyGateWeb` (Vue 3 + Vite prerendered static site) ships five pages: home, docs, configuration reference, releases, and changelog:

<table>
  <tr>
    <td align="center" width="50%"><strong>Home</strong> · <code>/</code><br><img src="docs/screenshots/web-home.png" alt="PolyGate home"></td>
    <td align="center" width="50%"><strong>Docs</strong> · <code>/docs/</code><br><img src="docs/screenshots/web-docs.png" alt="PolyGate docs"></td>
  </tr>
  <tr>
    <td align="center" width="50%"><strong>Configuration</strong> · <code>/config/</code><br><img src="docs/screenshots/web-config.png" alt="PolyGate configuration reference"></td>
    <td align="center" width="50%"><strong>Releases</strong> · <code>/releases/</code><br><img src="docs/screenshots/web-releases.png" alt="PolyGate releases"></td>
  </tr>
  <tr>
    <td align="center" colspan="2"><strong>Changelog</strong> · <code>/changelog/</code><br><img src="docs/screenshots/web-changelog.png" width="50%" alt="PolyGate changelog"></td>
  </tr>
</table>

## Features

- **MCP gateway**: Built-in Streamable HTTP MCP Server exposing `polygate_list_agents` and `polygate_call_agent`. Listens on `127.0.0.1` only and validates the Bearer `ingressToken` at the ingress.
- **ACP Agent orchestration**: Register any local ACP Agent command (Claude Agent, Codex, Gemini CLI, goose, Qwen Code, etc.) and drive `initialize`, `session/new`, and `session/prompt` over stdio JSON-RPC.
- **Selectable approval modes**: Each Agent configures `approvalMode` (default `manual`: for policy-table Agents, switch to manual approval mode after `session/new` and before model configuration and `session/prompt`; `agent-default` keeps the Agent's own default; `mode:<id>` switches to a mode advertised by the session), and each call can override it with `approval_mode`. When an MCP override targets an Agent protected by the manual-approval policy, only omitting the argument, `manual`, or the policy-declared mode is allowed; other values fail with `PERMISSION_MODE_UNAVAILABLE` before a session is created. `session/request_permission` becomes an approval card; `selected(optionId)` is returned verbatim, and timeouts/cancellations reply `cancelled` without ever auto-allowing.
- **Invocation safety chain**: `TargetValidation → RecursionGuard → ConcurrencyGate → Execute`. Rejects self-calls, recursion cycles, and calls beyond `maxDepth`; returns `BUSY` when `maxConcurrent` is reached (no queueing).
- **Credential isolation**: `TokenVault` manages short-lived invocation credentials. Every invocation gets a random 32-byte token injected into that session's `mcpServers` config so the child Agent can call back into PolyGate for nested invocations; the token is revoked on terminal state. Settings exposes audit records and token verification.
- **Observable pipeline**: Topology graph/invocation list, invocation sessions, timeline, tool-call cards, ACP protocol-frame inspector, context usage, and permission-request progress.
- **Menu bar topology panel**: Persistent macOS menu bar app icon that shows the icon only (no title text), with the current primary route chain `caller → PolyGate → target Agent` exposed as the icon's accessibility label. Hovering or clicking the icon opens a borderless topology panel centered below the status item (hover preview does not steal focus; clicking pins it for keyboard interaction, and Escape closes it), showing gateway state, a live invocation count summary (total, running, waiting), a miniature topology, a caller legend, and a locatable invocation list; clicking a route or **Open live pipeline** jumps to the full topology, selecting the invocation with its inspector expanded, or closing the inspector for the full topology canvas.
- **Configuration hot reload and adjustable limits**: `ConfigDirectoryWatcher` debounces `config.json` and `agents.json` changes by 300 ms. The first six `GatewayLimits` are editable in Settings → Configurable limits and saved by rebuilding the runtime; config changes during active invocations are deferred. Invalid external edits are rejected, and corrupt files are backed up as `<name>.corrupt-<timestamp>` before defaults are restored.
- **ACP protocol layer**: ACP JSON-RPC types and Codable semantics come from vendored `ACPModel` ([`aptove/swift-sdk`](https://github.com/aptove/swift-sdk) v0.2.5, Apache-2.0); strict stdio transport, process supervision, permission approval, outgoing-frame redaction, and ordering guarantees remain PolyGate-owned.
- **Subagent observability**: Supports the ACP v1 Subagent Sessions opt-in, showing subagent hierarchy, title/description/state, capabilities and context usage, child-session timelines, and `session_message` cards; supports subagent permission requests and targeted cancellation.
- **Agents management**: Add, edit, and delete local Agents; probe versions, capabilities, and model lists; run `发起调用测试`; lock command editing and deletion while invocations are active.
- **Online library**: Built-in catalog of 10 ACP Agents, 8 MCP Servers, and 5 documents with online sync, online configuration, and source-build installation flows.
- **Desktop experience**: Single-window SwiftUI workbench, Simplified Chinese / English UI, auto / light / dark appearance, collapsible sidebar.
- **Application updates**: Packaged apps query the latest stable GitHub Release after launch and every 24 hours; new versions are downloaded, verified, replaced in place, and relaunched automatically. Restart waits until no invocation is active. Settings shows the current version, an automatic-update toggle, and Check for Updates.

## Architecture and Flow

### System architecture

![PolyGate system architecture](docs/diagrams/architecture-en.png)

The composition root for ingress wiring lives in `Sources/PolyGateApp/AppContainer.swift`: `ConfigStore → JSONAgentRegistry → TokenVault / EventBus / PermissionBroker / GatewayEndpoint / ACPAgentSessionFactory / InvocationCoordinator / InvokeAgent / MCPServerHost / IngressAuthenticator / GatewayHost → AppRuntime → AppModel`.

The in-app updater lives in `Sources/PolyGateAdapters/Update/` and `Sources/PolyGateUI/App/Controllers/UpdateController*.swift`: `GitHubAppUpdater` / `UpdateController` query the latest stable Release, `UpdateChecksums`, `UpdatePackageVerifier`, and `UpdateWorkspace` verify and stage the download, then `UpdateInstaller` / `UpdateInstallHelperScript` backup, replace, re-verify, relaunch, or roll back the app in place. `AppContainer` also wires `ConfigDirectoryWatcher` for configuration hot reload and runtime rebuilds.

### Sequence of one invocation (with approval mode selection)

![Sequence of one invocation with approval mode selection](docs/diagrams/sequence-en.png)

### Invocation states and cancellation

- The main flow order is fixed: call argument validation (including MCP policy checks on `approval_mode`) → `session/new` → approval mode handling (`manual` / `agent-default` / `mode:<id>`) → explicit model configuration (if any) → `.prompting` → `session/prompt` → terminal state. When an MCP call matches `PermissionModePolicy` and the target Agent requires manual approval, overriding it with `agent-default` or a looser `mode:<id>` fails with `PERMISSION_MODE_UNAVAILABLE` before a session is created.
- Permission requests are accepted only in `prompting` / `waitingForPermission` states. Duplicate IDs, terminal states, cancelling invocations, or mismatched states are rejected or answered with cancellation.
- If the user clicks cancel or `permissionTimeout` elapses while waiting, PolyGate answers `cancelled` to the Agent and cancels the invocation; it **never automatically selects allow**.
- Active invocations, pending permissions, event history, and short-lived token changes are all projected to the workbench through `EventBus`.

### ACP subagent sessions (v1)

- `initialize` explicitly declares `protocolVersion: 1`, the `clientCapabilities.subagents: {}` opt-in, and `clientInfo`; it does not declare `fs` / `terminal` capabilities.
- `session/update` ownership is validated against the outer `params.sessionId`; `subagent_update` declares a child session and applies field patches (`title`, `description`, `capabilities`, `state`, `cwd`, `additionalDirectories`). A child can only be declared once and cannot be moved or form a cycle.
- Child updates cover message/thought chunks, tool calls, plans, context usage, notices, `state_update`, and `session_message` / `session_message_chunk`. Root and child stream state, tool-call merging, and session messages are isolated; child item IDs use the `subagent:<sessionId>:` prefix.
- Subagent permission requests keep their own scope. Cancellation is available only while the root invocation is active and the child declares `capabilities.cancel`; PolyGate cancels that child's pending permissions first, then sends `session/cancel` for that child session only, without ending the root invocation.
- Lifecycle boundary: the child shares the root's ACP subprocess. When the root `session/prompt` response arrives, the event stream completes and cleanup `shutdown`s the process; the process is not extended and no background connection is kept. Child events arriving after terminal state are dropped, and the UI shows "Disconnected / Status unconfirmed".

### Permission approval modes

The policy table is defined in `Sources/PolyGateDomain/Permission/PermissionModePolicy.swift` and matches by `libraryId` and executable aliases (such as `claude-agent-acp` and `codex-acp`):

| Agent | Manual mode (`configId` / mode value) | Policy |
| --- | --- | --- |
| Claude Agent (`acp-claude`) | `mode` / `default` (display name Manual) | Switch to manual approval mode under `manual` |
| Gemini CLI (`acp-gemini`) | `mode` / `default` | Switch to manual approval mode under `manual` |
| goose (`acp-goose`) | `mode` / `approve` | Switch to manual approval mode under `manual` |
| Codex (`acp-codex`) | `mode` / `read-only` | Switch to manual approval mode under `manual`; policy records minimum version `2.0.0` |
| Qwen Code (`acp-qwen`) | `mode` / `default` | Switch to manual approval mode under `manual` |
| Cursor (`acp-cursor`) | `mode` / — | Marked unsupported; no switch under `manual` |
| Amp (`acp-amp`) | `permission` / — | Marked unsupported; no switch under `manual` |
| OpenCode / Cline / OpenCodeReview | — | Marked unsupported; no switch under `manual` |

Approval mode is determined in two layers: the Agent configuration `approvalMode` supplies the default, and the call argument `approval_mode` (or the approval mode selector in the invoke sheet) overrides it per call. Omitting the call argument inherits the target Agent configuration:

| Value | Behavior |
| --- | --- |
| `manual` (default for legacy configurations) | For policy-table Agents, switch to manual approval mode; Agents marked unsupported by the policy keep their own default behavior without a switch request |
| `agent-default` | Send no mode switch request and keep the Agent session's own default approval behavior |
| `mode:<id>` | Switch to the mode advertised by the target session in `configOptions` / legacy `modes` (for example Claude's `acceptEdits` or `bypassPermissions`); an explicitly chosen `mode:` value in the Agent configuration or invoke sheet takes precedence over the policy table and is not constrained by the `manual` policy. When overriding an Agent protected by the manual-approval policy through MCP `polygate_call_agent`, only omitting the argument, `manual`, or the policy-declared mode (such as Claude's `default` or Codex's `read-only`) is allowed; other values are rejected with `PERMISSION_MODE_UNAVAILABLE` before the session starts |

Implementation notes:

- `ApprovalMode` (`Sources/PolyGateDomain/Permission/ApprovalMode.swift`) persists as a string: `manual`, `agent-default`, or `mode:<id>`; the id after `mode:` must not be empty.
- `approval_mode` on MCP `polygate_call_agent` accepts these three formats; a non-string value or an unparsable `ApprovalMode(rawValue:)` returns `INVALID_PARAMS`.
- Manual-approval policy protection: when MCP calls a target Agent matched by `PermissionModePolicy` with `requiresManualApprovalMode`, the caller may not override the approval mode to `agent-default` or any other `mode:<id>` (including modes that weaken approval, such as `acceptEdits` or `bypassPermissions`); such overrides are rejected with `PERMISSION_MODE_UNAVAILABLE` before a session is created. Only omitting the argument, `manual`, or the policy-declared mode value is allowed.
- `ACPAgentSession` parses `configOptions` from the `session/new` response (preferring the select option with `category == "mode"` or `id == "mode"`, flattening grouped options and deduplicating), while remaining compatible with legacy `modes` / `session/set_mode`; selectable modes and their names are stored in `AgentObservedInfo.modeOptions`.
- `manual` uses the policy table's manual mode id (Claude/Gemini/Qwen use `default`, goose uses `approve`, Codex uses `read-only` with minimum version `2.0.0` enforced).
- When a new session has no `currentValue`, the previous observed mode is not overwritten; runtime `config_option_update` and `current_mode_update` notifications update the observed model.
- When a switch is required, a missing mode, switching failure, or a session that does not implement `ApprovalModeConfigurable` fails the invocation with `PERMISSION_MODE_UNAVAILABLE` before `session/prompt`.
- After handling succeeds PolyGate publishes a lifecycle timeline entry: `权限模式：mode = <id>（手动审批）` for `manual`, `权限模式：沿用 Agent 默认（未切换）` for `agent-default`, and `权限模式：mode = <id>（自定义）` for a custom mode; workbench `AgentObservedInfo.currentMode` is synchronized to the actual mode. The Agent editor and card show the configured `approvalMode`, and the invoke sheet can override it for a single call.

## Quick Start

### Requirements

- macOS 14.0 (Sonoma) or later; Apple Silicon and Intel are both supported (Releases provide a universal arm64 + x86_64 binary).
- Xcode 26.3 (Swift 6.2.4) or a compatible Swift 6.2+ toolchain (CI pins Xcode 26.3 on the `macos-15-intel` runner).
- The first build requires network access to resolve SwiftPM dependencies; exact versions are pinned in `Package.resolved`.
- At least one local ACP Agent, such as Claude Agent ACP. The built-in Online Library lists install hints and commands for each Agent; for example, Claude Agent uses the upstream package `@agentclientprotocol/claude-agent-acp` (start it with `npx -y @agentclientprotocol/claude-agent-acp@0.120.1`).

### Installer package (Recommended)

Download `PolyGate-<version>-macos-universal.pkg` from [GitHub Releases](https://github.com/2373434278/PolyGate/releases/latest) and open it, then follow the macOS Installer steps: Continue → Agree → Install. The package installs `PolyGate.app` into `/Applications` (universal for Apple Silicon and Intel). Launch PolyGate from Applications after installation.

- Releases also include `PolyGate-<version>-macos-universal.zip` and `SHA256SUMS.txt`; the `.zip` is used by the curl installer below, and `SHA256SUMS.txt` verifies both the `.zip` and the `.pkg`.
- The `.pkg` includes a welcome page, MIT license, and conclusion page. Both the app and the installer are ad-hoc signed and not signed or notarized with an Apple Developer ID. If Gatekeeper blocks the `.pkg` on first open after a browser download, right-click it and choose Open, or allow it in System Settings → Privacy & Security. If prompted for an administrator password during installation, enter the password of your logged-in account.

### One-line install (curl)

Install the latest GitHub Release (the script resolves the latest release automatically and downloads `PolyGate-<version>-macos-universal.zip`):

```bash
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash

# Pin a version / choose an install directory
curl -fsSL https://raw.githubusercontent.com/2373434278/PolyGate/main/install.sh | bash -s -- --version 0.1.3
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

Package a universal `.app`, zip archive, and `.pkg` installer (arm64 + x86_64):

```bash
./scripts/package-app.sh
# Optional: --version 0.1.3 --build 1 --output dist --skip-build
```

The script builds release binaries with `arm64-apple-macosx14.0` and `x86_64-apple-macosx14.0`, merges them into a universal binary with `lipo`, collects SwiftPM resource bundles, writes version metadata from `Support/Info.plist`, and ad-hoc signs the app. It then uses `pkgbuild` to create a component package and `productbuild` to assemble a `.pkg` with welcome, license, and conclusion pages (installing to `/Applications` by default). Outputs:

- `dist/PolyGate.app`
- `dist/PolyGate-0.1.3-macos-universal.zip`
- `dist/PolyGate-0.1.3-macos-universal.pkg`
- `dist/SHA256SUMS.txt` (checksums for both zip and pkg)

`dist/` is ignored by `.gitignore`. App metadata lives in `Support/Info.plist` (Bundle ID `dev.polygate.app`, version `0.1.3`, minimum system `14.0`). When running a local source build, the `*.bundle` resource bundles generated by SwiftPM must remain next to the `PolyGate` executable; `package-app.sh` places them under `Contents/Resources` automatically.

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
5. In the workbench **Pipeline**, inspect topology, sessions, timeline, and permission cards; the macOS menu bar icon shows only the icon (its accessibility label carries the primary route chain), and hovering or clicking it opens the topology panel with gateway state, current invocation counts, miniature topology, caller legend, and locatable invocations—clicking a route or **Open live pipeline** jumps to the full topology and locates the invocation (or closes the inspector). In **Settings**, start/stop the gateway, change the port, verify tokens, inspect the short-lived token audit, view the current version, toggle automatic updates, or click Check for Updates.

### Data directory and portable runs

- Default data directory: `~/.polygate/` (hidden directory); on first launch, an existing legacy `~/Library/Application Support/PolyGate/` directory is migrated automatically. `ConfigDirectoryWatcher` watches the directory with a 300 ms debounce; invalid external edits are rejected while the current config is kept, and corrupt `config.json` / `agents.json` files are backed up as `<name>.corrupt-<timestamp>` before defaults are restored or the file is rewritten.
- Override it with `POLYGATE_DATA_DIR=/path/to/dir` for testing, demos, or isolated data. For example:
  ```bash
  POLYGATE_DATA_DIR=/tmp/polygate-data swift run PolyGate
  ```
- Directory permissions are `0700` and file permissions are `0600`; `config.json` stores `port`, `ingressToken`, and configurable limits (`limits`), while `agents.json` stores the array of registered Agents (including `approvalMode`). Configuration files are written atomically via temporary files and read back to verify; changes to `config.json` during active invocations are deferred, then the runtime is rebuilt while preserving the gateway's running state.
- `updates/` stores staged update downloads, helper installer scripts, the install log, and the install result file.

### Application Updates

Packaged apps check shortly after launch and query the latest stable GitHub Release every 24 hours by default (skipping prereleases and drafts):

- Only stable releases are used. Assets are fixed to `PolyGate-<version>-macos-universal.zip` and `SHA256SUMS.txt`, and asset URLs must use `https://github.com/...`.
- After downloading, PolyGate verifies the zip SHA-256 against `SHA256SUMS.txt`; extracts with `/usr/bin/ditto` and checks the bundled `PolyGate.app` bundle id (`dev.polygate.app`), `CFBundleShortVersionString`, `LSMinimumSystemVersion`, current CPU architecture via `lipo`, and `codesign --verify --deep --strict`. No code from the downloaded package is executed during verification.
- Once verified, the helper script starts only when no invocation is active: it waits up to 60 seconds for the old process to exit, backs up the original app in the target directory, copies and re-verifies the new app, replaces it in place, and relaunches automatically. On failure it rolls back, keeps the original app, and shows the failure reason in Settings after restart. Results are written to `updates/install-result.txt`: success is consumed and deleted by the new version; failure is retained to suppress automatic retries of that version.
- Updates preserve the data directory (including `POLYGATE_DATA_DIR`). The app must live in a user-writable directory (for example `/Applications` or `~/Applications`) and must be a packaged build rather than a development build. Read-only locations and development builds disable automatic updates and show the reason; PolyGate never asks for an administrator password or elevates privileges.
- Check for Updates in Settings runs the same flow immediately. Regardless of the automatic-update toggle, a newer version is downloaded, verified, installed, and relaunched. Automatic checks skip a version whose install previously failed; manual checks clear the failure marker and retry.
- Versions `v0.1.2` and later include the built-in updater; `v0.1.1` and earlier have no updater and must be manually installed once using the `.pkg`/`.zip` (for example `v0.1.2`) before automatic updates work. Update integrity relies on HTTPS, the release's own `SHA256SUMS.txt`, and local signature verification, without Sparkle or an Apple Developer ID; publisher identity depends on GitHub repository permissions and TLS.

## Version History

The complete user-facing changelog lives on the Web site's Changelog page (`PolyGateWeb/` route `/changelog/`) and in the repository's [GitHub Releases](https://github.com/2373434278/PolyGate/releases); each Release body comes from `docs/release-notes/v<version>.md` in this repository. Summary:

| Version | Date | Highlights |
| --- | --- | --- |
| `v0.1.3` | 2027-01-01 | Cross-page top status bar with compact route topology, icon-only macOS menu bar topology panel, and prototype-aligned workbench UI (pipeline topology/graph/list views, agent cards, library toolbar) |
| `v0.1.2` | 2027-01-01 | In-app automatic updates, selectable approval modes (`manual` / `agent-default` / `mode:<id>` with MCP policy protection), configuration hot reload and adjustable limits, Qwen Code policy, settings integration |
| `v0.1.1` | 2026-12-31 | ACP subagent sessions (v1), ACPModel protocol layer, macOS `.pkg` installer release |
| `v0.1.0` | 2026-12-31 | First public release: MCP gateway, invocation safety chain, manual approval, credential isolation, live pipeline, and online library |

## CI and Releases

- **CI (`.github/workflows/ci.yml`)**: Runs on pushes to `main`, pull requests, and manual dispatch. A GitHub-hosted `macos-15-intel` runner selects Xcode 26.3 (Swift 6.2.4), then runs `swift build` and `swift test`, and calls `scripts/package-app.sh` to produce the universal `.app`, zip, and `.pkg`. It verifies both architectures, ad-hoc signature, `.pkg` payload (app architectures, version, `/Applications` install location, license), and SHA-256, then uploads the build artifacts (kept for 7 days). The real `claude-agent-acp` integration test stays skipped in CI.
- **Automatic releases (`.github/workflows/release.yml`)**: Runs when a `v*` tag is pushed or manually triggered. It first validates that the tag matches `CFBundleShortVersionString` in `Support/Info.plist` (the tag must be `v<version>`), runs build, tests, and universal packaging, then creates or updates the GitHub Release and uploads `PolyGate-<version>-macos-universal.pkg`, `PolyGate-<version>-macos-universal.zip`, and `SHA256SUMS.txt` (`CFBundleVersion` uses the GitHub Actions `run_number`). The Release body uses `docs/release-notes/v<version>.md` when present and falls back to GitHub-generated notes otherwise. Tags containing `-` (such as `v0.2.0-beta.1`) are marked as prereleases automatically; `install.sh` and the built-in updater use the latest stable Release by default, and the updater verifies downloaded zips against its `SHA256SUMS.txt`.
- **Publishing a new version**:

  ```bash
  # 1. Update CFBundleShortVersionString in Support/Info.plist (for example, 0.1.3 -> 0.2.0)
  # 2. Write user-facing changes to docs/release-notes/v0.2.0.md
  # 3. Commit and push
  git commit -am "release: v0.2.0"
  git push origin main
  # 4. Push the matching tag to trigger the Release workflow
  git tag v0.2.0
  git push origin v0.2.0
  ```

  When the `Release` workflow is triggered manually, it creates or updates the Release for the `v<version>` tag corresponding to the current `Support/Info.plist` version.

## MCP Interface

- **Endpoint**: `http://127.0.0.1:7432/mcp` (port configurable, range `1024...65535`, default `7432`).
- **Protocol**: MCP Streamable HTTP; Server name `PolyGate`, version `0.1.3`.
- **Authentication**: Every request must include `Authorization: Bearer <ingressToken>`; missing or invalid credentials return `401 {"error":"unauthorized"}` without `WWW-Authenticate` (to avoid clients entering OAuth discovery). Other paths return 404.
- **Exposed tools**:

| Tool | Description | Input |
| --- | --- | --- |
| `polygate_list_agents` | Lists enabled Agents visible to the caller (excluding the caller itself, sorted by name/ID); returns a JSON array of objects with `id`, `name`, `model`, `models`, `approvalMode`, `modes`, `modeOptions`, and `currentMode` | No parameters; `additionalProperties: false` |
| `polygate_call_agent` | Calls another registered Agent with a text prompt and returns the final response | `agent` (required), `prompt` (required), `cwd` (optional), `model` (optional), `approval_mode` (optional: `manual` / `agent-default` / `mode:<id>`; omitted inherits the target Agent's `approvalMode`; for Agents protected by the manual-approval policy only omission, `manual`, or the policy-declared mode is allowed); `additionalProperties: false` |

Before entering `InvocationCoordinator`, `polygate_call_agent` executes: `TargetValidation` (missing/disabled checks) → `RecursionGuard` (rejects self-calls, cycles, and excessive depth) → `ConcurrencyGate` (returns `BUSY` at capacity, no queueing) → `ExecuteInvocation` (validates the caller, resolves the working directory, starts and awaits the coordinator).

## Permissions and Security Model

- **Loopback binding**: The gateway binds `127.0.0.1` only and does not provide TLS. It is designed for local use and must not be exposed to a LAN or the public internet.
- **Two token layers**:
  - `ingressToken`: Static ingress credential for external MCP clients, stored in local `config.json` and masked by default in the UI.
  - Short-lived invocation token: Minted by `TokenVault` when each session is created (32 random bytes, base64url encoded), bound to `CallerContext(source: .agent, parentInvocationID, depth)`, injected into the ACP session's MCP `headers.Authorization`, and revoked at the invocation's terminal state; audit records are visible in Settings.
- **Approval modes**: Agents default to `manual` (supported Agents switch to manual approval mode before prompt); users can explicitly choose `agent-default` or `mode:<id>` in the Agent configuration (`approvalMode` in `agents.json`) or per call (`approval_mode` / invoke sheet). Regardless of mode, `session/request_permission` is never auto-approved; timeouts and cancellations cancel the invocation and return `cancelled`.
- **Resource limits** (`GatewayLimits` defaults; the first six are editable under Settings → Configurable limits and saved to `config.json` `limits`, applied by rebuilding the runtime; the remaining internal limits are fixed):

| Setting | Default | Meaning |
| --- | --- | --- |
| `maxConcurrent` | `16` | Maximum concurrent invocations (editable, 1–256) |
| `maxDepth` | `4` | Maximum nested invocation depth (editable, 1–32) |
| `invocationTimeout` | `300s` | Per-invocation inactivity timeout (editable, 1–86400 s; reset by session events, protocol frames, or permission handling) |
| `permissionTimeout` | `120s` | Permission request wait timeout (editable, 1–86400 s) |
| `maxPromptBytes` | `64000` | Prompt size limit in bytes (editable, 1024–16777216 B) |
| `maxOutputCharacters` | `32000` | Output text character limit (editable, 1000–10000000 chars) |
| `eventHistoryLimit` | `500` | Event history limit (fixed) |
| `finishedRootLimit` | `50` | Retained finished root invocations limit |
| `maxLineBytes` | `4 MiB` | ACP single-line frame limit |
| `stderrRingBytes` | `16 KiB` | stderr ring buffer limit |

### Known limitations

- Only the macOS desktop app and SwiftPM project are provided; no Windows or Linux builds.
- The gateway uses plain HTTP and binds to loopback only; it is not suitable for cross-host access.
- ACP Agents marked unsupported by the policy table are not forced into manual approval mode under `manual`; their permission behavior depends on the Agent implementation. Under `agent-default` no Agent is switched and permission behavior follows the Agent's own default configuration. Under `mode:<id>`, the id must be advertised by the target session, otherwise the invocation fails with `PERMISSION_MODE_UNAVAILABLE` before prompt; MCP overrides for Agents protected by the manual-approval policy remain constrained by the policy table.
- The `.pkg` and `.app` provided in Releases are ad-hoc signed and not signed or notarized with an Apple Developer ID; if Gatekeeper warns, right-click and choose Open, allow the item in Privacy & Security, or remove the quarantine attribute.
- Built-in updates support only stable GitHub Releases, require a packaged build with the updater in a user-writable location, and `v0.1.1` or earlier must manually install the first updater-enabled version (for example `v0.1.2`). With ad-hoc signing, package integrity is guaranteed by HTTPS, `SHA256SUMS.txt`, and local `codesign --verify`, not by Apple Developer ID identity.
- The real `claude-agent-acp` integration test is skipped by default; set the environment variable and install the executable to run it (see [Testing](#testing)).

## Package and Project Structure

### Swift Package targets

The project is a single Swift Package (`Package.swift`, `swift-tools-version: 6.1`) targeting `macOS 14+`, with the executable product `PolyGate`. Dependencies are pinned exactly:

| Dependency | Version | Purpose |
| --- | --- | --- |
| `modelcontextprotocol/swift-sdk` | `0.12.0` | MCP protocol models and Streamable HTTP server |
| `hummingbird-project/hummingbird` | `2.30.0` | Local HTTP gateway (`GatewayHost`) |
| `aptove/swift-sdk` `ACPModel` | `v0.2.5` (vendored, Apache-2.0) | ACP JSON-RPC and ACPModel protocol types (copies only `Sources/ACPModel` into `Vendor/ACPModel`) |
| `apple/swift-collections` | `1.7.8` | `Collections` module used by the vendored `ACPModel` |

| Target | Type | Dependencies | Responsibility |
| --- | --- | --- | --- |
| `PolyGateDomain` | Library | — | Pure domain models and contracts: `GatewayError`, `GatewayConfig`, `GatewayLimits`, `ProtocolFrame`, `InvocationState`, `AgentConfig`, `AgentObservedInfo`, `Permission`, `PermissionModePolicy`, `MCPToolContracts`, etc. |
| `PolyGateCore` | Library | `PolyGateDomain` | Use-case orchestration and ports: `InvocationCoordinator` (lifecycle, run, model switch, permissions), `InvokeAgent` chain, `AgentObservationProbeRunner`, `PermissionBroker`, `TokenVault`, `EventBus`, `AgentFileStore`, and `Ports` protocols (`AgentSession`, `ModelConfigurableSession`, `ApprovalModeConfigurable`, etc.) |
| `ACPModel` | Library (vendored, `Vendor/ACPModel/Sources`) | `Collections` (`swift-collections`) | ACP v1 JSON-RPC and session-update DTO types and Codable semantics; excludes the SDK's `Protocol`/`ClientConnection`/`StdioTransport` |
| `PolyGateAdapters` | Library | `PolyGateDomain`, `PolyGateCore`, `ACPModel`, MCP, Hummingbird | External adapters: ACP session/protocol-frame parsing, JSON config and Agent registry, MCP server/tools/ingress auth, gateway host and probes, online library fetching and source-build installation, system Agent probing |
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
├── install.sh                     # curl one-line installer (downloads the zip from GitHub Releases)
├── .github/
│   └── workflows/
│       ├── ci.yml                 # Build, test, universal app+pkg packaging, artifact upload
│       └── release.yml            # Build and publish GitHub Releases on v* tags
├── scripts/
│   └── package-app.sh             # Universal arm64 + x86_64 .app, zip, and .pkg installer packager
├── Support/
│   └── Info.plist                 # App bundle metadata (dev.polygate.app / 0.1.3 / macOS 14+)
├── Vendor/
│   └── ACPModel/                  # vendored aptove/swift-sdk v0.2.5 ACPModel (Apache-2.0, with UPSTREAM.md and LICENSE)
├── docs/
│   ├── diagrams/                  # README architecture and sequence diagrams (rendered PNGs and src/*.mmd sources)
│   └── screenshots/               # README screenshots (1600×1003 PNG)
├── Sources/
│   ├── PolyGateApp/               # Executable entry point and composition root
│   │   ├── PolyGateApp.swift      # @main, window config (1180×760, min 1040×680), AppDelegate
│   │   ├── AppContainer.swift     # Config -> registry -> services -> coordinator -> MCP -> gateway -> AppModel wiring
│   │   └── MenuBarController.swift # Menu bar icon-only status item, centered borderless topology panel, main-window activation
│   ├── PolyGateDomain/            # Pure domain layer, no external dependencies
│   │   ├── Agent/                 # AgentConfig, AgentCommandIdentity, AgentObservedInfo, AgentProtocol, AgentVersion, SubagentProtocol
│   │   ├── Gateway/               # GatewayError, GatewayConfig, GatewayLimits, CallerContext, MCPToolContracts, ProtocolFrame
│   │   ├── Invocation/            # InvocationSnapshot, InvocationState, PipelineEvent, PrecheckReport, OutputBuffer, SessionItem
│   │   ├── Permission/            # Permission, PermissionModePolicy, ApprovalMode
│   │   ├── Token/                 # TokenAuditRecord, ContextUsageSnapshot
│   │   └── Update/                # AppVersion (x.y.z parsing and comparison)
│   ├── PolyGateCore/              # Use-case orchestration and port abstractions
│   │   ├── Invocation/            # InvocationCoordinator(+Run/+Lifecycle/+ModelSwitch/+Permissions), InvokeAgent, ports/runtime/formatting, AgentObservationProbeRunner
│   │   ├── Library/               # LibraryPorts
│   │   ├── Ports/                 # Ports.swift: AgentSession, ModelConfigurableSession, ApprovalModeConfigurable, AgentObservationProbing, ProtocolFrameReporting, AgentRegistry, TokenVaulting, PermissionResolving, GatewayHost ports
│   │   ├── Services/              # AgentFileStore, EventBus, PermissionBroker, TokenVault
│   │   └── Update/                # AppUpdatePorts (AppUpdateServicing, UpdateRelease, StagedUpdate, etc.)
│   ├── PolyGateAdapters/          # External system adapters and infrastructure
│   │   ├── ACP/
│   │   │   ├── Protocol/          # ACPFramingBuffer, ACPModeConfigurationParser, ACPPayloadMapper, ACPSubagentOwnership, ACPWireCodec, ACPProtocolFrameFormatter/Spool
│   │   │   └── Session/           # ACPAgentSession(+Messaging/+Protocol/+Transport), ACPAgentSessionFactory
│   │   ├── Config/                # AppPaths, AtomicFileStore, ConfigStore, ConfigStoreError, ConfigDirectoryWatcher, JSONAgentRegistry
│   │   ├── Infrastructure/        # SystemAgentProbe, SourceBuildInstaller, LibraryOnlineFetcher, LoginShellPath
│   │   ├── MCP/                   # GatewayHost, MCPServerHost, MCPToolExecutor, MCPTools, IngressAuthenticator, GatewayHTTPProbe, HTTPShim, PortProbe
│   │   ├── Protocol/              # ProtocolFramePayload
│   │   └── Update/                # GitHubReleaseClient, UpdateChecksums, UpdatePackageVerifier, UpdateInstaller, UpdateInstallHelperScript, GitHubAppUpdater, UpdateWorkspace
│   ├── PolyGateUI/                # SwiftUI desktop interface
│   │   ├── App/                   # State (AppModel+..., PipelineProjection, AppRuntime, UIModels), Views (RootView, MenuBarTopologyPanel), Controllers (InvokeFlow, ModelCatalog, Preferences, TokenProbe, UpdateController)
│   │   ├── Agents/                # AgentsScreen, AgentCardView, AgentEditorSheet/State
│   │   ├── Design/                # Theme, Controls, Content (MarkdownLiteView, CodeBlock, SyntaxHighlighting, DiffView), Permissions/PermissionBox
│   │   ├── Library/               # Catalog (LibraryCatalog/Data), Models, State (LibraryStore, etc.), Views
│   │   ├── Localization/          # PGI18n, PGI18nDynamicRules, ResourceBundle
│   │   ├── Pipeline/
│   │   │   ├── Inspector/         # InvocationInspector, TimelinePane, SessionDerivation, ToolCallCard, ProtocolPane, ContextPane
│   │   │   ├── Screen/            # PipelineScreen, InvokeSheet, SessionFlowView
│   │   │   └── Topology/          # PipelineTopologyView, TopologyGraph/Layout/Nodes/Edges, TopologyGraphCache, TopologyPipModel/Popover/PanelMap/Geometry/Palette/Icons/CanvasSupport
│   │   ├── Settings/              # SettingsScreen
│   │   └── Resources/
│   │       ├── AgentIcons/        # light/ and dark/ PNGs; ATTRIBUTION.txt (Lobe Icons, MIT)
│   │       └── i18n/              # en.json, zh-CN.json
│   └── ...
└── Tests/
    ├── PolyGateDomainTests/       # InvocationStateMachineTests (error codes and state machine), AppVersionTests (version parsing and comparison)
    ├── PolyGateCoreTests/         # CoordinatorCancellationRaceTests, InvokeAgentChainTests, ModelSelectionTests, PermissionBrokerTests, PermissionFlowTests, PermissionModeTests, RichInvocationTests, SubagentSessionTests
    ├── PolyGateAdaptersTests/     # ACPModeConfigurationTests, ACPWireCodecTests, ACPSubagentTransportTests, ACPTransportTests, MCPServerTests, MCPProtocolFrameTests, ConfigAndRegistryTests, ConfigDirectoryWatcherTests, GitHubReleaseClientTests, UpdateInstallerTests, UpdatePackageVerifierTests
    ├── PolyGateUITests/           # I18nCatalogTests, LibraryCatalogTests, LibraryOnlineSyncTests, PipelineModelTests, SubagentPresentationTests, PrototypeFeatureModelTests, SourceBuildInstallerTests, SystemAgentProbeTests, UpdateControllerTests, TopStatusTopologyTests, TopologyPipModelTests
    ├── PolyGateE2ETests/          # GatewayE2ETests
    └── PolyGateTestSupport/       # SharedTestSupport (fake sessions, fake gateways, etc.)
```

### Configuration and data files

- **`config.json`**: `{ "port": 7432, "ingressToken": "<random token>", "limits": { "maxConcurrent": 16, "maxDepth": 4, "invocationTimeoutSeconds": 300, "permissionTimeoutSeconds": 120, "maxPromptBytes": 64000, "maxOutputCharacters": 32000 } }`. Port range `1024...65535`, `ingressToken` must be non-empty; missing `limits` falls back to defaults and can be edited in Settings → Configurable limits.
- **`agents.json`**: Array of `AgentConfig`, each with `id` (UUID, immutable after creation), `name`, `command`, `arguments`, `environment`, `enabled`, `icon`, `libraryId`, and `approvalMode` (`manual` default / `agent-default` / `mode:<id>`; invalid values decode back to `manual`, and MCP overrides for policy-protected Agents remain constrained by the policy table).
- The data directory can be overridden with `POLYGATE_DATA_DIR`; writes use temporary files + atomic replacement and are read back to verify. `ConfigDirectoryWatcher` validates and hot-reloads external edits with a 300 ms debounce; invalid writes are rejected and keep the current config, and corrupt files are first backed up as `<name>.corrupt-<timestamp>` before defaults are restored (or `agents.json` is rewritten). Changes to `config.json` during active invocations are deferred, then the runtime is rebuilt while preserving the gateway's running state.
- The online library catalog snapshot contains 23 entries: 10 ACP Agents, 8 MCP Servers, and 5 documents. Agent icons come from [Lobe Icons](https://github.com/lobehub/lobe-icons) (MIT); see `Sources/PolyGateUI/Resources/AgentIcons/ATTRIBUTION.txt`.
- **`updates/`**: `staging/v<version>/` holds the downloaded zip and extracted app; `install-helper-<UUID>.sh`, `install.log`, and `install-result.txt` are created by the helper installer script. `install-result.txt` records the last install's `success`/`failure` outcome; success is read and deleted by the new version, while failure is retained to suppress automatic retries of the same version.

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
swift test --filter ACPWireCodecTests
swift test --filter ACPSubagentTransportTests
swift test --filter SubagentSessionTests
swift test --filter SubagentPresentationTests
swift test --filter AppVersionTests
swift test --filter UpdateControllerTests
swift test --filter GitHubReleaseClientTests
swift test --filter UpdatePackageVerifierTests
swift test --filter UpdateInstallerTests

# Real claude-agent-acp integration test (requires claude-agent-acp installed locally)
POLYGATE_RUN_REAL_AGENT_TESTS=1 swift test --filter ACPTransportTests/testRealAgentManualApprovalModeSelection
```

- The real Agent integration test requires `POLYGATE_RUN_REAL_AGENT_TESTS=1` and `claude-agent-acp` on `PATH`; otherwise it is skipped with `XCTSkip` and the reason is printed.
- `PermissionModeTests` verify: a Claude Agent invocation switches to manual approval mode before `session/prompt` and records the timeline; missing capability or switching failure fails with `PERMISSION_MODE_UNAVAILABLE` before prompt; `agent-default` sends no switch request and records the inherit timeline; a custom `mode:<id>` switches and publishes a custom timeline; a per-call `approval_mode` overrides the Agent configuration; non-policy Agents do not trigger a switch under `manual`.
- `PermissionFlowTests` verify permission request/response, timeout, cancellation, and concurrent waiting without regression.
- `ConfigDirectoryWatcherTests` verify 300 ms debouncing, external config/Agents hot reload, rejected invalid edits keeping the current config, corrupt-file backup and fallback, and atomic writes with read-back verification.
- `ACPTransportTests/testRealAgentManualApprovalModeSelection` verifies real protocol frames contain `session/set_config_option`, `configId == "mode"`, and `value == "default"`, and observes `currentMode == "default"`.
- `ACPWireCodecTests` and `ACPSubagentTransportTests` (with `Fixtures/acp_subagent_fixture.py`) verify ACPModel outbound encoding, strict inbound error mapping, `subagent_update` / `session_message` patch semantics, and targeted subagent cancellation.
- `SubagentSessionTests` verify root/child stream isolation, subagent record updates, targeted cancellation of subagent permissions, and terminal cleanup; `SubagentPresentationTests` cover the subagent tree, terminal disconnect/unconfirmed-status display, and cancellation availability.
- `AppVersionTests` verify `v0.10.0 > v0.9.9`, `v1.2.3 == 1.2.3`, and that missing segments, prerelease strings, and non-numeric input are rejected.
- `UpdateControllerTests` cover manual/automatic checks, download verification and staging, the idle gate, install and relaunch, failure-result suppression and manual retry, cancelling automatic checks when auto-update is off, reading success/failure results at launch, and unsupported-location states.
- `GitHubReleaseClientTests`, `UpdatePackageVerifierTests`, and `UpdateInstallerTests` cover Release metadata/asset validation, `SHA256SUMS.txt` parsing, version/architecture/signature verification, and install-result-file parsing and cleanup.
- Web site verification runs inside `PolyGateWeb/`: `make test` (`vue-tsc --noEmit` and Vitest) and `make e2e` (after building, Playwright checks prerendering, CSP, accessibility, and mobile navigation across the five routes: home, docs, config, releases, and changelog).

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
- [Aptove Swift SDK](https://github.com/aptove/swift-sdk) (`ACPModel` protocol types, Apache-2.0, vendored under `Vendor/ACPModel`)
- [Lobe Icons](https://github.com/lobehub/lobe-icons) (Agent icons)
- The upstream maintainers of all ACP Agents and MCP Servers

## License

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

This project is open source under the [MIT License](LICENSE).
