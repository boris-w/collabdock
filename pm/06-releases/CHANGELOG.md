# Changelog

本项目变更日志遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 与语义化版本规范，并与 `pm/` 编号体系联动。

## [Unreleased]

### Fixed
- **PR 在等待确认时有新提交**，收到新的审查请求后会更新原卡片的标题、提交和变更统计，保留上轮会话与触发信息。若 Aries 派发时发现提交不一致，点击「重试」会从 GitHub 刷新原卡片，等待再次确认。
- **新建 Aries 审查会话与 Lody 使用相同的 PR 标题格式**，例如 `🐱 #482 修复保存时的配置丢失`。两者共用「设置 → 审查工具 → 会话标题前缀」，保留已保存的自定义前缀或空值。续聊和已手动命名的会话保留原标题。改名失败不影响审查跟踪和用量记录。
- **补齐本机 Aries 审查的模型动态思考强度（Effort）支持**：
  - `AriesClient` 解析 `get_providers_snapshot_request` 中各模型的 `thinkingOptions`（有序 `id`/`label`）、`isDefault` 与 `defaultThinkingOptionId`；`AppSettings` 与 `ExecutionPlan` 新增可选 `ariesEffort`（旧配置平滑解码为 `nil`，不混用 Lody `ReasoningEffort` 枚举）。
  - 派发新 Aries 会话时按目标模型（或默认模型对应明确 `isDefault` 的模型）实时目录严格校验 `ariesEffort`，原样透传为 `agent.config.thinkingOptionId`（未设置时省略以跟随 Aries 默认，且继续保持省略 `modeId`）；不支持或已消失的档位 fail-closed 阻断派发，绝不静默降档或借用其他模型选项；创建超时幂等指纹包含有效档位。
  - 确认卡片（Aries 新会话模式）与「设置 → 审查工具 → 本机 Aries 审查」在模型下方新增紧凑「强度 / Effort」选择器（含「跟随默认」；无可用档位时隐藏；切换 Provider/模型清理不兼容项；原 Aries 会话续聊保持远端配置不覆盖，单卡修改不动全局设置；已保存档位消失时给出明确提示与一键恢复入口）。
  - `ReviewUsageRun` 新增 `ariesEffort`，CSV 导出按 Aries 显式值输出（未覆盖时留空，不再写入 Lody 的 `effort`）并规范转义特殊字符。

### Added
- **本机 Aries 桌面端 PR 审查支持**：
  - `CollabDockCore` 新增 `AriesClient`、`LocalAriesTransport`、`AriesProvider`、`AriesError` 与 `AriesBackend`（抽象 `ReviewBackend` 协议并保留 `ExecutionBackend` 兼容）：通过本机 loopback WebSocket v1（`127.0.0.1` + `~/.aries/service/aries.pid` 与 `local-credential`，绝不记录密钥且拒绝非 loopback 地址）读取就绪 Provider 与动态可选模型，派发及续聊 Aries 会话。
  - **本地仓库与 Worktree 生命周期**：GitHub PR 审查要求已有本地 Git 仓库，拉取 `+refs/pull/<N>/head:refs/collabdock/pr-<N>` 并严格核验 `headSHA`（Git 拉取报错先对完整输出剥离远端 URL 中的用户认证信息再截断，避免写入数据库或通知），绝不改动用户当前分支或工作区；默认使用 Aries 原生隔离 Worktree（`source.kind = "worktree"`、`baseBranch = headSHA`，创建超时放宽至 120 秒，仅对同目录同参数的超时重试复用本次 `idempotencyKey`，显式停止重启或更换目录/参数一律创建新会话），由 Aries 自身按归档清理策略管理 Worktree 生命周期，也支持单卡或设置切换为直接在项目主目录运行。
  - **权限与明确错误/回退策略**：派发时不传 `modeId`（绝不请求 bypass/full-access），遵循 Aries 各 Provider 默认权限策略；会话等待用户授权时卡片显示「等待授权 / Needs Permission」并引导打开 Aries；等待子任务（`execution.phase = "waiting"` / `waitingOnWorkers > 0`）或已取消（`execution.phase = "canceled"`）时不再误判为审查完成。已选 Provider 或固定模型不可用、缺失本地目录或后端不匹配时一律 fail-closed 明确报错，绝不静默改用其他 Provider/默认模型或改派 Lody。
  - **Aries 复审默认续聊上一轮会话**，即使 PR 有新提交也保留原标题、模型和强度。跨提交时会在原会话目录核实 `refs/collabdock/pr-<N>` 指向目标提交，不切换分支或改动工作区。预览与派发的消息均附上前后两次的提交 SHA，提示 AI 核对 `HEAD` 后按目标提交审查。原会话忙碌、等待授权或子任务、目录缺失或核验失败时直接报错。可手动新建会话并选择复审或首次审查模板。跨工具复审始终新建会话。
  - **手动续聊 Aries** 支持在上一轮取消后发起新一轮。若原会话已归档，确认卡片会提前说明续聊将恢复会话及所属工作区和项目。恢复前后都核对会话 ID、状态、原目录和目标提交。等待授权、收件箱仍有待处理消息或子任务未结束时不会续聊。自动开始不会恢复归档会话或续接已取消的任务。
  - **停止会话**时会同步取消远端会话并保存解绑后的待确认状态。重启应用不会恢复已取消的会话。
  - **设置、卡片与全链路集成**：保留 Lody 为默认审查工具，设置页「审查工具」可切换全局默认工具（自动开始审查遵循此设置）并配置 Aries 默认 Provider（默认 Codex）、默认模型与隔离 Worktree；单张 PR 卡片可临时切换 Lody / Aries 而不改动全局默认或 Lody 偏好；支持 `aries://agent/<id>` 一键打开、后台状态轮询、停止取消（`cancel_agent_request`）、重启恢复监听、上下文用量回补与双语界面/截图。

### Fixed
- **刷新 Lody 目录时保留上次可用的 Agent、模型和模式**（#37）。同一工作区临时读取失败或 Agent 列表为空时，任务详情仍能显示已缓存的名称和选项。下次读取成功后会更新可用模型。
- 切换工作区时忽略旧工作区迟到的刷新结果。Lody 确认已移除最后一个本地项目或解绑最后一个仓库后，CollabDock 也会清除相应的缓存。

## [0.3.0] - 2026-12-10

相对 0.2.0 的变化。下面「要点」是面向使用者的汇总，再往下是逐条开发记录。

### 要点
- **收到请求可自动开始审查**（#21，默认关闭）：可限定仓库，复审默认接着上一个 Lody 会话；自动开始时发通知，带「打开 Lody / 停止」按钮；弹窗底栏可随时暂停。
- **👀 表示「正在审查」**（#21、#24，见 ADR-009、ADR-010）：Lody 会话派发成功后，在触发评论或 PR 上加 👀；你的回应发到 GitHub、停止审查或卡片结束后撤掉。这是 CollabDock 唯一的 GitHub 写操作，默认开启，关掉后完全只读。
- **我的 PR**（#31）：新标签页列出你发起的开着的 PR，按「要求修改 / 等待 review / 已通过」分组；有人提交 review 时发通知、标未读，菜单栏图标亮起圆点。只提醒，对 GitHub 全程只读。
- **复审更稳**：
  - 沿用上一轮的 Lody Agent 和模型（#25）；
  - 原 Lody 会话已归档时先自动恢复，恢复不了再新开会话（#30）；
  - 确认卡片恢复「模式」选择，默认跟随 Agent 自己的模式，不再悄悄切到 Plan（#26）。
- **「停止」真正停下**：同时取消 Lody 里正在跑的那一轮（#22），并结束本机 CLI 留下的子进程（#34）。
- **会话标题前缀可自定义**，默认 `🐱`，在 Lody 侧边栏里和普通会话一眼区分（#27、#28）。
- **交互修复**：
  - 点通知直接打开面板，并定位到对应卡片（#32）；
  - 按钮整块都能点到（#29）；
  - 列表滚动不再掉帧（#33）；
  - 去掉残留的「草稿」措辞（#23）。

### 安装与要求
- macOS 14+，`gh` 已登录，Lody CLI 已登录（全局 `lody` 或 `npx -y lody@latest`）。
- DMG 为本机 ad-hoc 签名、未经 Apple 公证，首次打开需右键 →「打开」，或执行 `xattr -dr com.apple.quarantine /Applications/CollabDock.app`。

### 开发记录（按时间）

### Changed
- **Lody 审查会话标题前缀改为可自定义，默认 `🐱`** (`PR #28`)：
  - `LodyConfig` 新增持久化字段 `sessionTitlePrefix`（默认 `LodyConfig.defaultSessionTitlePrefix` = `"🐱"`；旧配置平滑回退为 `🐱`，显式留空保留为空表示不加前缀）与 `sanitizedSessionTitlePrefix(_:)`（去首尾空白与控制字符/换行，按 `Character` 最多 8 字符，单个 emoji 计 1 字符）。
  - `AgentSessionRunner.formatLodySessionTitle(item:hasDedicatedProject:prefix:)` 默认前缀改为 `🐱` 并清理输入（为空时不加前缀且不留前导空格）；`LodyBackend` 使用 `config.sessionTitlePrefix` 命名新会话。
  - 「设置 → Lody」新增「会话标题前缀 / Session Title Prefix」输入框（占位符 `🐱`）与实时预览，并更新中英文截图。
- **Lody 审查会话标题前缀由 `CR` 改为 `🔍`** (`PR #27`)：
  - `AgentSessionRunner.formatLodySessionTitle` 为 PR 条目生成 `🔍 #<编号> <标题>`（独立归属到仓库 Lody 项目时）或 `🔍 <仓库短名> #<编号> <标题>`，方便在 Lody 侧边栏一眼与普通会话区分；非 PR 条目保持原有前缀，已有会话不改名。
- **👀 语义收紧为「审查进行中」：你的回应发到 GitHub、停止审查或卡片结束后精准撤掉 CollabDock 加的 👀** (`PR #24`, `ADR-010`)：
  - 新增 `StartReactionRecord` 与 `CollaborationItem.startReaction`（旧数据平滑解码为 `nil`）；`PullRequestReacting.addReaction` 在 201 / 200 时均返回包含集合地址、表情 ID 与本次本地时间的记录（响应缺少有效 `id` 时抛错），`ReviewExecutionService` 在派发成功后同步写入结果与数据库（加 👀 失败不记录且不影响审查结果）。
  - 新增 `ReactionRemovalOutcome`、`PullRequestReacting.removeReaction` 与 `GitHubReactionTarget.isTrustedRecord`：删除前严格重校验协议、主机（不区分大小写）、端口、无 userinfo/query/fragment/`%`、正整数 `reactionID` 以及本 PR / 仓库评论 `reactions` 路径，不可信记录直接返回 `.invalidRecord` 且绝不发请求；仅网络/5xx/无 token 返回 `.retryLater` 保留记录，204/404/401/403/无效记录均清掉记录。
  - GraphQL PR 状态批量查询新增 `comments(last: 20)` 与 `PRRemoteCommentEntry`；`PRStateReconciler.startReactionRemovals` 检出在 `addedAt` 之后严格出现本人已提交 review（`COMMENTED` / `APPROVED` / `CHANGES_REQUESTED`，不含 `PENDING`）或 PR 对话评论的卡片（登录名不区分大小写）。
  - `AppCoordinator` 在停止、停止并换个设置重来、通知「停止」、标为完成、删除、状态同步归档（合并 / 关闭 / Approve，含 `prStateUpdates` 路径）以及本人回应落库时撤掉 👀（「已评论」「要求修改」仍留在收件箱）；每轮状态同步先重试已归档卡片上残留的记录（无其他查询目标时也执行），关闭 👀 开关后仍按规则清理已有记录。

### Fixed
- **修复停止审查时 CLI 遗留子进程未被终止的问题** (`PR #34`)：
  - `ProcessCancellationToken` 在 `process.run()` 成功后记录子进程所属进程组 ID（`getpgid(pid)`，严格校验 `pgid > 0 && pgid != getpgrp()` 防止误发给宿主进程组），取消时直接 `killpg(pgid, SIGTERM)` 终止整个进程组（移除先前先单独 `kill(pid, SIGTERM)` 且依赖 `process.isRunning` 的实现），并在 1.5 秒宽限后若该进程组仍存活且未解绑时补发 `killpg(pgid, SIGKILL)`。
  - `AgentSessionRunner.executeStreaming` 在 `process.run()` 前检查取消状态、`run()` 后通过 `recordStartedProcess(_:)` 处理 `bind` 与 `run()` 之间的取消竞态，并在返回前 `defer` 调用 `unbind(_:)` 解绑及递增 `generation`，确保运行结束后再取消或延时升级绝不向可能被复用的 pgid 发信号。
- **修复点击通知没有弹出菜单栏面板的问题** (`PR #32`)：
  - `SystemIntegrating` 新增 `showMenuBarPanel()`，`AppCoordinator` 在 `onNotificationSelectedItem` 中点击通知正文时主动弹出菜单栏面板并路由到对应卡片（收件箱活跃卡片切至收件箱并打开详情、「我的 PR」切至「我的 PR」并打开详情、已删除/已归档卡片仅弹出面板且不留悬空详情请求）；通知动作按钮（打开 Lody / 停止 / 在 GitHub 打开）照旧直接执行，不弹面板。
  - `SystemIntegrationService.showMenuBarPanel()` 先激活应用（处理 `LSUIElement` 后台异步激活及隐藏态），通过窗口追踪与 `MenuBarExtra` 窗口检测判断面板是否已可见——已可见时直接置前不误关，未可见时优先在当前屏幕的 `NSStatusBarWindow` 中触发 `NSStatusBarButton.performClick(nil)`。
  - `MenuBarContentView` 对 `requestedDetailItemID` / `requestedMyPRDetailID` 的 `.onChange` 启用 `initial: true`，确保应用启动后首次通过点通知冷打开面板时也能直达对应详情页。
- **优化菜单栏弹窗浅色模式列表滚动掉帧与轮询刷新开销**：
  - 将 `CDInsetCard`（`DesignSystem.swift`）与顶部 `tabPill`（`MenuBarContentView.swift`）的浅色阴影从整棵内容子树下沉至背景形状的 `ShapeStyle.shadow(.drop(...))`，避免浅色模式下每次滚动/悬停触发整张卡片子树的离屏阴影光栅化。
  - `CoreL10n` 与 `AppL10n` 将系统语言解析、`.lproj` Bundle 查找结果（含缺失缓存）、词典表与 `Locale` 实例改为一次性静态缓存，消除高频 `L(...)` 调用中的重复系统语言查询与文件系统查找。
  - `MyPRGrouping.sections` 为标准 20 字符 UTC ISO-8601 时间戳提供零分配快路径并复用加锁 `ISO8601DateFormatter`，`AuthoredPullRequest.group` 增加零分配快路径与 `group(using:)` 复用入口；`AppCoordinator` 缓存 `myPRSections`、`myPRUnreadCount`、`completedAuthoredPullRequests`、`inboxItems`、`completedItems` 等派生集合并仅在结果变化时写回；`MyPRListView` 与 `MyPRRowView` 每次 `body` 仅计算一次分组列表与 `pr.reviewers`。
  - 消除 `AppCoordinator` 后台轮询（`startMonitoringLodySession`、`syncMyPRsIfNeeded`、`performSync`、`reconcileInboxGitHubPRStates`、`updateProgress`、`applyLodySnapshot`）在值未变化时的冗余 `@Observable` 写入，并提取独立 `PopoverFooterBar` 隔离底栏同步状态观察粒度，避免轮询状态切换触发整个列表重算。
- **修复续聊已归档 Lody 会话直接失败的问题：自动先恢复再续聊，无法恢复时回退新开会话** (`PR #30`)：
  - `LodyBackend.execute` 仅针对续聊原 Lody 会话（`continueSessionIncremental` 且上一轮 Lody 会话 ID 非空）先执行 `lody session show <id> --json [--workspace]`（容忍 JSON 前的非 JSON 传输日志行），检测到 `session.isArchived == true` 时提示「原 Lody 会话已归档，正在恢复…」并执行 `lody session restore <id> --json [--workspace]` 后再 `session chat`；若 `show` 失败或不可解析则不阻塞、照常 `chat`；若 `chat` 仍报 `"archived"` 则仅重试一次 `restore` + `chat`（绝不死循环）。
  - 恢复失败时改用复审模板（`.freshSessionIncremental`）新开 Lody 会话并在 `AgentRunResult.fellBackToNewSession` 标记为 `true`，不沿用旧会话 ID；所有子命令均显式传会话 ID、在中性临时目录启动、剥离宿主敏感环境变量并提取 JSON 错误。
  - `ReviewExecutionService` 在回退新开会话时将结果标记为非续聊、卡片摘要写为「原 Lody 会话无法恢复，已新开会话。」、用量记录记为 `.freshSessionIncremental` 并持久化新会话句柄。
- **修复「收件箱 / 已完成」切换、确认卡片强度分段、用量范围切换等按钮透明留白处点不到的问题** (`PR #29`)：
  - 在 `DesignSystem.swift` 新增 `CDPlainButtonStyle`（保留 `.plain` 无系统边框外观，给 label 应用 `.contentShape(Rectangle())` 并附带轻微按下透明度反馈），让整块 frame（含 padding 与透明背景区域）均可点击。
  - 将 App 中全部 `.buttonStyle(.plain)` 替换为 `CDPlainButtonStyle()`，并将 `Import`、`Resume`/`Pause`、`Dismiss` 等按钮原本位于按钮外部的 padding/胶囊背景移入 `label` 内部，保持外观不变的同时扩大热区至完整视觉范围。
- **恢复 Lody 会话模式选择器，默认「跟随 Agent 默认」且不再静默回退到 Plan / 只读模式** (`PR #26`)：
  - `AgentCommandBuilder.resolvedLodyMode` 移除 `readOnlyModeID` / `sandboxPolicy == .readOnly` 兜底：模式为 `nil`、空字符串或 `__agent_default__` 时在 `lody session create` 与 `lody session chat` 中均不传 `--mode`，由 Lody 按 agent 自身默认模式运行；仅在显式选择模式时传参。
  - `AppCoordinator.preferredLodyMode(forAgentConfig:)` 仅在存在且该 agent 仍支持已存模式时返回，否则返回 `__agent_default__`（移除 `readOnlyModeID → plan → read-only → 首项` 兜底链）；新增 `lodyModeOptions(for:)` / `lodyModeOptions(forAgentConfig:)`，首项为「跟随 Agent 默认 / Follow Agent Default」后接生效 agent 目录模式并去重（续聊原会话使用上一轮 agent）；新审查确认运行时保存所选模式（含 `__agent_default__`），续聊复审不修改偏好。
  - 确认卡片恢复「模式 / Mode」选择器（续聊模式列出上一轮 agent 的模式），「设置 → Lody」恢复「默认模式 / Default Mode」选择器，并更新中英文截图。
- **修复续聊复审未沿用上一轮 Lody Agent 与模型的问题，并更新复审策略文案** (`PR #25`)：
  - `CollaborationItem` 新增持久化字段 `dispatchedLodyAgentConfig` 与 `dispatchedModel`（空值、空白或 `"default"` 记为 `nil`，失败不记录，兼容旧数据解码）；`PreviousReviewContext` 新增 `lodyAgentConfig`，由 `InboxSyncService.findPreviousReview` 透传到下一轮。
  - `AppCoordinator.defaultPlan(for:)` 在续聊原 Lody 会话时沿用上一轮的 agent 与模型（模型不在该 agent 列表或未知时退回 `"default"` 不传 `--model`，绝不使用默认 agent 记住的模型）；旧数据通过用量账本 `lodyAgentName` 与当前 Lody 目录反查并按模型 ID 或显示名还原，查不到时保持未知 agent 与 `"default"` 模型。
  - `AppCoordinator.confirmAndRun` 在续聊原会话时不再改写 `defaultAgentConfig` 或对应 agent 记住的模型/模式；`LodyBackend.buildCommand` 在未知 agent 续聊时不回退到默认 agent 的配置。
  - 新增 `ReviewContinuityMode.shortLabel(in:)` / `displayName(in:)`，将中英文复审策略文案统一改为模板描述（移除「增量 / Diff」措辞）；`TaskDetailView` 续聊模式下显示「原 Lody 会话 · <Agent> · <短 ID>」，模型下拉仅列出该 agent 的模型，切到「新开会话」时切回默认 agent 选择器。
- **移除界面与完成通知中残留的「草稿 / Draft」措辞** (`PR #23`)：
  - Lody 审查完成系统通知标题从「CollabDock · 草稿已就绪 / Draft Ready」改为「CollabDock · 审查完成 / Review Finished」。
  - `MenuBarContentView` 中 `.draftReady` 状态与非 Lody 历史卡片兜底标签统一改为「审查完成 / Reviewed」；设置页通知开关文案改为「有新请求或审查完成时发送 macOS 原生通知」。
  - 同步更新 `PreviewSnapshotter` 演示文案并重新生成菜单栏图标状态截图（中英文）。
- **修复「停止 / 停止并换个设置重来」未真正取消 Lody 远端审查轮次的问题，并补齐自动开始通知交互按钮** (`PR #22`)：
  - Core 新增 `SessionCancelling` 协议并由 `LodyBackend` 实现：调用 `lody session cancel <sessionId> --json [--workspace <ws>]`（中性临时 cwd、剥离敏感环境变量、npx 回退一致、提取 stdout JSON error；空会话 ID 直接抛错且绝不启动 lody 以防回退到 `LODY_SESSION_ID`）。
  - App `ExecutionBackendFactory` 新增 `makeSessionCanceller(config:)`，`cancelRunningItem` 与 `stopAndReconfigureItem` 对仍在运行（或状态未知）的 Lody 会话真正发起取消，卡片回到待确认，取消失败写入 `lastSystemNotice`。
  - 新增 `NotificationAction`（`openLody` / `stop`）与 `SystemIntegrating.onNotificationAction`，为「已自动开始」系统通知注册带「打开 Lody / 停止」按钮的通知类别并由 `AppCoordinator` 接管回调。

### Added
- **「我的 PR」第一期（Review 感知）** (`PR #31`)：
  - Core 新增 `AuthoredPullRequest`、`AuthoredReview`、`AuthoredPRState`、`AuthoredReviewState`、`MyPRGroup`、`MyPRSection`、`MyPRGrouping`、`MyPRSettings`、`MyPRReviewEvent`、`MyPRActivityDetector` 与 `MyPRSyncService`：严格按 GitHub review 语义计算每个 reviewer 的卡片状态（有结论取最新 `APPROVED`/`CHANGES_REQUESTED`，否则取最新 `COMMENTED`，忽略 `DISMISSED`/`PENDING`）与每轮每 reviewer 最多一条的新 review 通知事件；首次发现静默已知，忽略本人/机器人/范围外仓库。
  - `GitHubConnector` 实现 `AuthoredPullRequestFetching`（全程只读）：先搜索 `is:pr is:open author:@me`，按 `updated_at` 指纹跳过未变化 PR，再以每批最多 25 条批量 GraphQL 拉取 `reviews(last: 50)`、待审人与未解决讨论数，并对消失的已跟踪 PR 查询最终合并/关闭状态；严格校验 `repository_url` 白名单防止 GraphQL 注入。
  - `TaskStore` 与 `SQLiteTaskStore` 新增 `authored_pull_requests` 表及对应读写/删除接口。
  - App 新增「收件箱 | 我的 PR | 已完成」三标签页、按「要求修改 / 等待 review / 已通过」分组的卡片与详情页（仅提供「标为已读」与「在 GitHub 打开」）、macOS 原生通知与点击直达、菜单栏未读圆点、已完成归档「我的 PR · 已合并 / 已关闭」与统一清空、以及「设置 → 触发规则」中的「我的 PR」配置分组（跟踪开关、通知类型勾选、忽略机器人、多选仓库范围）。
- **可选的「收到请求自动开始审查」与「开始审查时在 PR 上标记 👀」** (`PR #21`, `ADR-009`)：
  - 新增 `AutoStartSettings`（默认关闭、仅勾选 `reviewRequested`、支持 `owner/*` 仓库白名单、复审默认继续、开始通知与暂停状态，支持逐字段容错解码）与 `AutoStartPolicy.shouldAutoStart`，`AppSettings` 新增 `autoStart` 与 `markReviewStartWithReaction`（默认开启）。
  - 新增 `CollaborationItem.wasAutoStarted` 与 `triggerCommentAPIURL`（兼容旧数据解码）；`GitHubConnector` 在通知与 Search 通道记住触发评论 API 地址，并实现 `PullRequestReacting.addReaction(.eyes, to:)` 与严格同源路径校验的 `GitHubReactionTarget.endpoint(for:apiBaseURL:)`（兼容 GitHub Enterprise base path，不可信地址一律退回 PR 本身）。
  - `ReviewExecutionService` 在 Lody 后台会话派发成功后（首轮或复审，手动或自动）按开关添加一次 👀，失败静默忽略不影响审查结果；这是 CollabDock 唯一的 GitHub 写操作。
  - `AppCoordinator` 在同步到符合规则的新请求时自动以 `defaultPlan(for:)` 派发（手动 `+` 导入永不自动开始，暂停期间不补派），改发「已自动开始」通知并对连续相同的自动开始失败错误去重（中间成功后重新计数）。
  - UI 新增「设置 → 触发规则」自动开始分组与独立 👀 开关、收件箱「⚡ 自动 / 自动开始失败」标签、弹窗底栏「自动审查：开启中 / 已暂停」与暂停/恢复按钮，以及详情页顶部自动开始横条（「打开 Lody / 停止 / 停止并换个设置重来」）。

## [0.2.0] - 2026-11-28

首个打包发布版本（0.1.0 是开源时的源码快照，未单独发布）。下面「要点」是这个版本相对开源时的净变化；再往下是逐条开发记录，其中有些功能在本周期内先加后删（如 Codex 续聊、双模型会诊），以「要点」为准。

### 要点
- **执行方式只保留 Lody**（#14，见 ADR-008）：确认卡片里选 Lody Agent（Claude Code / Codex / Antigravity 等），后台派发会话，复审接着同一个 Lody 对话。直连 Claude / Codex / agy CLI、CollabDock 自己写的 GitHub Pending 草稿、双模型会诊、本地报告都已移除；旧设置和历史数据照常加载。
- **提示词只发你的模板**（#16）：分「首次审查 / PR 更新后复审」两个模板，默认带 PR 链接，跟随界面语言；不再附加系统内容和 PR 标题、描述、diff 等外部文字。
- **英文界面**（#13）：界面支持简体中文与英文，默认跟随系统，可在设置里切换。
- **收件箱更准**：同一个 PR 只保留一张卡片，归档里也不重复（#10、#12、#15）；作者没推新提交、只是再次请你 review 也能触发（#7）；你是 reviewer 的 PR 上被直接 @ 就触发；没有 GitHub 网页通知时 3 分钟内发现新请求，打开弹窗自动同步（#11）。
- **用量与耗时**：每一轮复审单独计时，续聊只计新增上下文（#9）。
- **更轻的派发**：不再计算没人用的 diff，每次派发都刷新本地 PR 分支，Lody 里的 agent 总能看到最新提交（#18）。

### 安装与要求
- macOS 14+，`gh` 已登录，Lody CLI 已登录（全局 `lody` 或 `npx -y lody@latest`）。
- DMG 为本机 ad-hoc 签名、未经 Apple 公证，首次打开需右键 →「打开」，或执行 `xattr -dr com.apple.quarantine /Applications/CollabDock.app`。

### 开发记录（按时间）

### Removed
- **移除工作区准备阶段不再被消费的 `git diff` / `git log` 增量与全量 Diff 计算** (`PR #18`)：
  - `PreparedWorkspaceContext` 移除 `unifiedDiff`、`incrementalDiff`、`incrementalCommitLog`、`wasForcePushed`；`WorktreeManaging` 移除 `computeIncrementalChanges` 及 `prepareContext` 的 `previousReviewedSHA` 参数；`WorktreeManager` 删除 `computeIncrementalRange` 及主目录/隔离 Worktree 路径中的 `git diff` / `git log` 步骤，保留 PR head/base 拉取与 detached worktree 创建。
  - `LodyBackend.prepareWorkspace` 每次派发到本地项目时（无论首次审查还是复审、无论是否启用隔离 Worktree）均调用 `refreshRemoteRefs` 刷新远端分支引用，并移除不再使用的 `Computing incremental fix diff since ...` 进度文案与词库条目。
- **移除系统提示词拼装与 `injectPresetPrompt` 开关** (`PR #16`)：不再向 Lody 附加系统安全约束段、`<untrusted_*>` 数据块、PR 标题/描述/评论/分支名/diff/提交记录、拉取对比命令或输出格式要求；移除 `AppSettings.injectPresetPrompt`（旧配置静默忽略）、`AgentCommandBuilder.buildSafePrompt` / `sanitizeUntrustedContent` 及确认卡片/设置页中的注入开关。
- **收拢为仅 Lody 执行路径，移除直连 CLI 引擎及相关托管/回写链路** (`PR #14`)：
  - 移除直连 Claude Code / Codex / Antigravity (`agy`) CLI 后端（`DirectCLIBackend`）、直连命令构建（含 `claude --bg` 与 `agy --resume`）、托管结构化运行（managed structured run）及 JSON Schema 输出。
  - 移除双模型会诊（`CouncilSynthesizer` / `CouncilPartner` / `ExecutionPlan.councilPartner`）。
  - 移除 CollabDock 侧 GitHub Pending Review 回写、行内评论校验与本地 Markdown 报告生成（`CollaborationSink`、`DeliveryContext`、`DeliveryMode`、`GitHubReviewFormatter`、`DiffLineValidator`、`GitHubConnector.deliver` / `fetchPullRequestDiff` 与打开本地报告操作）。
  - 移除独立「审查语言」（`ReviewLanguage`）、`agy` 模型发现（`fetchAgyModels` / `parseAgyModelsOutput`）以及 Claude / agy 结构化流式输出解析。
  - 移除菜单栏确认卡片与设置页中的 4 引擎卡片、模式（Mode）、交付方式（Delivery）、运行模式（Launch Mode）、会诊（Council）及审查语言控件，设置页「AI 引擎」精简为「Lody」。

### Changed
- **发给 Lody 的提示词改为纯用户模板（首次审查 / PR 更新后复审）+ PR 链接** (`PR #16`)：
  - 新增 `PromptTemplateKind`（`firstReview` / `followUp`）与 `TaskPreset.followUpPromptInstructions`、`defaultTemplate(for:language:)`、`effectiveTemplate(for:language:)`；模板字段留空或仅含空白时自动使用当前界面语言的内置默认模板（中/英 × 首次/复审），旧版默认文案 `请帮我 review 这个 PR。` 加载时平滑迁移为空并保留 `id` 与 `name`。
  - `AgentCommandBuilder.buildPrompt` 仅渲染经校验的有限占位符（`{{pr_url}}`、`{{repo}}`、`{{number}}`、`{{head_sha}}`、`{{previous_sha}}`，其余 `{{...}}` 原样保留），有补充指令时空一行接在末尾。
  - 「设置 → 提示词与团队」改为「首次审查 / PR 更新后复审」双输入框（灰色占位符展示当前语言内置默认并列出支持的占位符）；确认卡片「预览提示词」直接展示即将发给 Lody 的原文。
- **全链路默认并统一走 Lody 后台会话（兼容旧数据平滑反序列化）** (`PR #14`)：
  - `AgentEngine.selectableEngines` 收拢为 `[.lody]`，`ExecutionBackendKind` 仅保留 `.lody`，`ReviewExecutionService` 仅注入单个 Lody `backend` 且结果统一为 `.backgroundDispatched`；历史旧数据中的 `claude` / `codex` / `agy` 引擎记录、`managedStructuredRun`、`.codeReview` 输出、`localReportPath` / `deliveryURL`、旧版设置键与用量账本标签均保持平滑解码，非 Lody 上一轮复审记录自动降级为新开 Lody 增量会话。
  - 菜单栏确认卡片将 **Lody Agent**（来自 `lody agent-config list`，支持工作区默认或指定 Agent）提升为主选项，同时保留工作区目录、复审策略与附加指示控制；`TriggerRuleEngine` 忽略 `--engine`/`--cli` 对已移除直连引擎的指定并不再从 `--model` 反推引擎；`EnvironmentDetector` 仅探测 `git`、`gh` 与 `lody`。

### Fixed
- **修复「已归档」列表同 PR 出现多张卡片的问题** (`PR #15`)：`AppCoordinator.completedItems` 过滤掉 `completionReason == .superseded` 的历史被取代轮次，不在「已归档」列表展示也不计入「已完成」数量，同时保留底层记录供复审上下文与用量统计使用；`clearCompletedItems()` 仍一并清理这些隐藏记录。
- **修复手动导入 PR 新一轮时未自动归档上一轮已处理卡片的问题** (`REQ-002`)：`InboxSyncService` 抽出共用归档规则 `archiveSupersededRounds` 并新增 `importPullRequestResult` 返回被归档条目，`AppCoordinator.importPullRequest` 同步更新列表，使手动「+」导入与自动同步一致保持同 PR 仅一张活跃卡片。
- **修复 Lody 续聊复审及超 1 小时审查耗时丢失与累计上下文重复计入问题** (`REQ-014`)：
  - `LodySessionUsageSnapshot` 暴露 `lastMessageAt` 并新增 `roundDurationSeconds(since:)`（按最后一条消息时间减去本轮派发时间计算，移除 1 小时静默上限）；`AppCoordinator` 的卡片摘要与用量账本同步改用对应用量记录的 `createdAt` 作为本轮派发起点。
  - 统一 `syncPendingLodyUsage` 与实时监控回补逻辑：续聊同一 Lody 会话时用量账本仅计入相对同会话更早且已同步轮次的新增上下文（上下文发生压缩变小时记录当前上下文、不记负数），避免重复统计上一轮用量。
- **修复同提交 Re-request review 漏报与通知仅走邮件时漏检 `@mention`** (`REQ-002`, `REQ-010`)：
  - `PollRequest` 新增 `viewerLogin`（由 `InboxSyncService` 从 `currentHandle` 透传）；`GitHubConnector` 在 Notifications 与 Search 两条通道拉取 `review_requested` PR 时查询 `/issues/{number}/timeline`，当本人最近一次提交 review 之后存在发给本人的新 `review_requested` 事件时，将请求时间追加到 revisionKey（其余情况及拉取失败保持原有 `head.sha` 键，升级零重报）。
  - `GitHubConnector.evaluatePRAutoCompletion` 识别同提交第 N 轮复审卡片，避免把上一轮在同 SHA 上留下的 `CHANGES_REQUESTED` / `APPROVED` 旧结论套用到新卡片上。
  - `mentions:@me` 兜底搜索从仅 403 触发扩展为在 15 分钟 reconcile 周期同样执行（配合 `updated_at` 指纹跳过无变化 PR），解决 `/notifications` 返回 200 空列表（通知仅走邮件）时 `@mention` 从未被检出的问题。

### Changed
- **缩短无通知场景下的 Search 发现延迟并支持弹窗打开自动同步** (`REQ-002`)：`InboxSyncRequest` 新增 `reconcileIntervalSeconds`（默认从 15 分钟缩短为 3 分钟）；新增 `AppCoordinator.popoverDidOpen()`（接入 `MenuBarContentView.onAppear`），打开菜单栏弹窗时若距上次 Search 对齐超过 60 秒即自动触发带对齐的同步（遵守限流退避并保留 PR 状态对齐），无需手动点击刷新。
- **后台会话复审消息不再内嵌 Diff 正文并加固 ref 命令注入防护** (`REQ-008`, `REQ-010`, `REQ-014`)：派发到长生命周期后台会话（Lody / `claude --bg`）的第 N 轮复审（含续聊、新开增量会话与 force-push 回退）改为仅传递上一轮审查提交、最新提交、新增提交列表以及基于整数 PR 编号（`git fetch origin pull/<n>/head`）与校验后十六进制 SHA / 白名单基线 ref 的 `git diff` 指令，杜绝分支名命令注入并避免大段 diff 撑爆会话上下文；直连 CLI 托管运行（`agy` / `claude` / `codex`）继续保留内嵌 `<untrusted_incremental_diff>`。
- 测试：补齐环境探测、GitHub PR 导入与批量状态查询（含 GraphQL 注入防护）、回写时拉取 diff、Lody 目录缓存与模型默认值等用例，`CollabDockCore` 行覆盖率 77.7% → 85.9%，CI 门槛提高到 80%。
- 开源并改为 GitHub PR 迭代：`main` 受保护（PR + CI 必须通过、仅 squash 合并）；CI 新增 `make coverage`，要求 `CollabDockCore` 行覆盖率 ≥ 75% 并在 Job Summary 输出逐文件覆盖率；新增 `AGENTS.md` 约定 AI 开发会话的 PR / TDD / 隐私规则；`pm/04-planning` 冻结，待办迁移至 GitHub Issues。

### Added
- **英文一等界面语言与独立审查语言支持** (`issue #4`)：
  - 新增 `ResolvedLanguage`（`zhHans` / `en`）、`AppLanguage`（跟随系统 / 简体中文 / English，无匹配系统语言时回退英文）与 `ReviewLanguage`（跟随界面语言 / 简体中文 / English），持久化至 `AppSettings`（旧配置与未知字段值平滑回退默认值）。
  - `CollabDockCore` 与 `CollabDockApp` 各自提供完整 String Catalog（`Localizable.xcstrings`），全量覆盖界面文案、模型/模式/状态标签、错误提示与流式进度，并将 `Package.swift` `defaultLocalization` 与 `Info.plist` `CFBundleDevelopmentRegion` 设为 `en`（同时声明 `en` / `zh-Hans`）。
  - `GitHubReviewFormatter`、`CouncilSynthesizer`、`DeliveryContext` 与 `ReviewExecutionRequest` 支持按 `reviewLanguage` 输出 Pending Review 正文、行内评论严重度标签、本地 Markdown 报告及双模型会诊合并文案（兼容旧调用默认 `.zhHans`）。
  - 「设置 → 工作区」新增「界面语言」（写入 App 级 `AppleLanguages` 覆盖并提供「立即重启」）与「审查语言」选择器；`scripts/package-app.sh` 同步打包 SwiftPM 资源 bundle 与 `.lproj` 目录；离屏截图工具与 `README.en.md` 同步支持中英文双语截图。
- **同 PR 单卡片防重、上一轮自动归档与参与 Review 的 PR 免关键词 `@mention` 触发** (`REQ-002`, `REQ-003`)：
  - 新增 `TaskCompletionReason.superseded` 与 `InboxSyncResult.supersededItems`：新一轮复审卡片入箱时，同 PR 仍停留在收件箱中的已处理卡片（草稿就绪 / 失败）自动归档至「已完成」并保留历史审查结果（界面展示「已进入第 N 轮」），同时通过 `previousReview` 与新一轮关联。
  - 同一个 PR 在收件箱中已存在「待确认」卡片时，后续事件仅标记已见、不重复建卡也不重复通知；同一次同步内命中多个事件时只保留一张卡片且优先保留 `reviewRequested`。
  - `IncomingCollaborationEvent` 新增 `viewerIsReviewer: Bool = false`：`GitHubConnector` 结合 PR `requested_reviewers` 与 issue timeline 判定当前用户是否为该 PR 的 reviewer（仍在请求列表或曾提交过非 pending review），命中时放行不带关键词的直接 `@我`（自 @、机器人、仓库黑名单、关闭提及等保护不变）。
- **Codex 增量复审续聊上一轮会话** (`REQ-010`)：支持将上一轮 Codex 审查会话继续用于第 N 轮复审（`codex exec resume <SESSION_ID> <PROMPT>`），通过 `-c sandbox_mode="..."` 保持只读/所选沙箱策略并由隔离 worktree 作为进程工作目录，补齐 Claude Code / Antigravity / Lody / Codex 全引擎续聊闭环。
- **猫坞 PeekCat 品牌图标与 6 态原生菜单栏矢量重塑** (`ITER-018`, `REQ-004`, `REQ-011`, `TASK-016`)：
  - 完成两轮交互式可爱系图标评选（归档于 `pm/05-iterations/assets/ITER-018/`），定稿「V2 暖杏小黑猫配色 × 歪头招手猫造型」1024×1024 母版（`Resources/AppIconMaster.png`），并升级 `scripts/generate-icon.swift` 采用 SwiftUI 原厂 `.continuous` 连续曲率 Squircle 生成 `Resources/AppIcon.icns`。
  - 新增 `PeekCatMenuBarIcon.swift` 18×18pt `@2x` 单色 Template 矢量渲染器，全面取代通用 SF Symbols；全状态保留歪头招手猫轮廓锚点，区分 `空闲 / 待确认(+数字) / 执行中(+数字+2.5s 轻眨眼) / 草稿就绪(^ ^ 笑眼+提示点) / 已暂停(45% 半透明打盹) / 同步异常(! 徽章)`。
- **PR Approve / 合并 / 关闭自动归档闭环** (`ITER-017`, `REQ-002`, `REQ-010`)：
  - 新增单次批量 GraphQL 轻量状态对齐（收件箱空时零消耗，点开菜单栏或同步时按 25s 节流自动对齐）：你在 GitHub 提交 `APPROVED` 或 PR `MERGED` / `CLOSED` 后自动归档至「已完成」并区分显示 `已 Approve` / `已合并` / `已关闭`。
  - 提交 `CHANGES_REQUESTED` 的 PR 保留在收件箱并标示 `待修复` 继续跟进；严格防多轮复审历史 Approve 误杀；可在「设置 → 触发规则」随时开关。
- **全引擎执行模式（Mode）自由可选与按 Agent 记忆** (`ITER-016`, `REQ-007`, `REQ-014`)：
  - 实时解析 `lody agent-config list --json` 返回的 `runConfig.modes`（如 Antigravity 的 `Plan / Default / Accept edits / Auto`，Claude Code 的 `Plan / Manual / Accept edits / Auto / Bypass permissions`，Codex 的 `Read-only / Agent / Agent (auto review) / Agent (full access)`），并同步支持直连 Claude / Agy / Codex 模式选择。
  - 在「设置 → AI 引擎」与菜单栏确认卡片（`Agent / 模型 / 强度 / 模式` 四项完整齐备，含复审续聊）均开放模式下拉选择并自动记忆，真实透传 `--mode` / `--permission-mode` / `--sandbox`。
- **邮件式极简收件箱与隐藏开发者模式** (`ITER-015`, `REQ-002`, `REQ-003`)：
  - 菜单栏首页重构为 `收件箱 | 已完成` 邮件式管理：移除底部引擎胶囊条与 `只读沙箱` 文案，顶部收拢为 4 图标；待审草稿与失败条目留驻收件箱并支持 `✓ 标为完成`、`🗑 单条删除` 与 `清空已完成`（保留本地用量账本与去重记录）。
  - 新增隐藏「开发者模式」（`设置 → 工作区` 底部版本号连点 5 次或设置窗内按 `⌘⇧D` 触发），开启后可一键加载/清空收件箱演示任务与统计示例数据（纯内存隔离，关闭即清理）。
- **Review 用量与成本统计面板** (`ITER-014`, `REQ-007`, `REQ-010`, `REQ-014`)：
  - 新增本地 SQLite `review_usage_runs` 账本，自动采集 Claude Code / Antigravity (`agy`) / Codex CLI 精确 Token（输入/输出/缓存/思考）与耗时，并支持 Lody 会话完成后通过 `lody session show --json` 异步回补真实上下文用量与模型。
  - 新增菜单栏「用量速览」二级页与设置页第 6 个 Tab「用量统计」（内置原生 `Swift Charts` 每日堆叠趋势图、按模型横向分布、活跃仓库 Top 3、审查明细流水、一键复制 CSV，以及 `USD ($)` / `CNY (¥)` 币种随时切换）。
- **重复审查闭环：增量 Commit Diff 与原会话续聊** (`ITER-013`, `TASK-015`, `REQ-010`, `REQ-014`)：
  - 修复 GitHub `review_requested` 通知误用旧评论 ID 去重的边界 Bug（改按 `pr.head.sha` 去重，推新代码再点 Re-request 必秒触发）。
  - 自动识别同 PR 历史审查记录，收件箱标示「第 N 轮复审」，确认卡片新增「复审策略」菜单（续聊原会话增量 Diff / 新开会话增量 Diff / 新开全量 PR）。
  - 计算 `上次SHA..最新SHA` 真实增量 Commit 日志与 Diff（检测到 rebase / force-push 自动回退全量并提示）；支持通过官方 `lody session chat` 续聊原 Lody 会话，或对 Claude / Antigravity 自动附带 `--resume`。
- **仓库目录映射可视化与 Worktree/主目录按需切换** (`ITER-012`, `REQ-006`, `REQ-014`)：设置页「工作区」实时列出自动发现的 `owner/repo → 本地目录` 映射，支持多副本一键切换（如 `backend` / `backend-2`）与原生目录选择器固定；菜单栏确认卡片新增「项目目录」行，默认独立 Git Worktree，可单次切换主目录或临时换目录。

### Fixed & Improved
- **GitHub 账号展示升级为头像 + 别名 + Handle** (`ITER-016`, `REQ-001`)：通过 `gh api user` 实时采集 GitHub 昵称（`name`）与头像（`avatar_url`），在内存缓存 `NSImage` 消除菜单栏弹窗闪烁，并在收件箱底栏与「设置 → 协作来源」同步展示圆形头像、在线状态角标与别名 + `@handle`。
- **Lody 会话精简标题与实时审查状态追踪** (`ITER-015`, `REQ-014`)：
  - Lody 侧边栏会话标题去冗余改为 `CR #编号 PR标题`（归属本地项目下不再重复显示 `[CollabDock] owner/repo`）；卡片顶部去掉多余 `GitHub · ` 前缀并中间省略，完整露出 PR 编号。
  - 新增 Lody 后台会话实时轮询追踪（`lody session show --json`）：卡片动态展示 `审查中（含实时上下文 Token） → 审查完成（含耗时与 Token） / 执行异常`，同步联动菜单栏运行状态、推送完成通知并自动回补本地 SQLite 用量账本。
- **修复 CLI 异常退出报错空白（吞掉 stdout JSON error）并加固 Lody 认证与 Fork PR 分支刷新** (`ITER-015`, `REQ-014`)：
  - `AgentSessionRunner.extractFailureMessage` 优先从 stdout/stderr 提取 JSON `error`/`message` 字段（彻底解决 `lody --json` 失败时 `stderr` 为空导致只显示 `code 1：` 空白提示的 Bug），并在检测到 Lody CLI Token 过期时直接引导运行 `npx lody login`。
  - `npx` 回退统一钉住 `lody@latest`，彻底杜绝复用本机 `~/.npm/_npx` 中陈旧的 `next`（staging）预发布缓存导致生产 Token 被误拒。
  - 剥离从宿主会话继承的 `LODY_*` / `ELECTRON_RUN_AS_NODE` 环境变量；`WorktreeManager.refreshRemoteRefs` 增加跨 Fork PR `refs/pull/<num>/head` 拉取回退。
- **修复 Lody 偶发「未找到可执行文件：lody」Bug** (`ITER-014`, `REQ-014`)：
  - 统一 `AgentSessionRunner.resolveExecutionBinary` 与 `AgentCommandBuilder` 的 Lody 可执行文件解析：优先全局 `lody`，缺失时无感自动回退至 `npx -y lody`（修复设置中关闭回退开关导致探测绿灯但执行报错的自相矛盾，以及冷启动环境探测未完成前立即发起审查的竞态问题）；移除设置页易误触的 `npx` 回退开关，并在 `confirmAndRun` 补齐冷启动按需环境探测。
- **AI 引擎设置页去耦合与文案消歧** (`ITER-012`, `REQ-007`, `REQ-014`)：`Lody.ai 工作区编排设置` 改为仅在默认引擎选中 `Lody` 时动态展示，移除了与「工作区」页重复的 Worktree 开关，并将目录来源标签改写为「源自 Lody」且标注全引擎共用。
- **精简预制任务模板与轻量化提示词** (`ITER-011`, `REQ-005`, `REQ-011`)：默认预制从 6 条精简为 1 条极简模板「Review 这个 PR（`请帮我 review 这个 PR。`）」，未修改过旧出厂模板的配置自动平滑精简，设置页支持按需新建与单条删除并明确标注「仅注入当前选中的 1 条」。
- **真实 PR 端到端验收与 5 处真实环境问题修复** (`ITER-010`, `TASK-014`, `REQ-006`, `REQ-007`, `REQ-014`)：
  - 新增 `lody project list --json` / `lody github list --json` 探测与三层智能工作区路由（优先命中 Lody 本地项目 `--local-project --worktree --branch` -> 云端已绑 `--repo` -> CollabDock 隔离 Worktree 路径），彻底解决未在 Lody 云端绑定 GitHub 仓库时 `--repo` 失败的问题，并为派发会话自动注入可读 `--title`。
  - 修复在同名 Node 项目目录（如 `Lody` 仓库本身）调用 `npx -y lody` 被本地 `package.json` 劫持的 Bug；修复 `WorktreeManager` `origin/<baseRef>` 拉取 refspec 与自动合并 Lody 本地项目仓库路径。
  - 修复 `agy` 当模型 ID 已编码强度后缀（如 `gemini-3.8-flash-high`）时与 `--effort` 冲突的问题；修复 `AgentStreamParser` 解析 `agy` 嵌套 `result.response` / `step_update.tool_name`；并在非后台托管模式直接安全内嵌 `<untrusted_pr_diff>` 供只读文件工具审查，避免无头沙箱因 Bash 拦截返回空响应。
  - 菜单栏收件箱新增 `+` 快捷导入栏，支持粘贴任意 GitHub PR 链接或 `owner/repo#编号` 立即进入确认与审查流程。
- **Lody 真实模型探测与 Agent/Model 两级联动** (`ITER-009`, `REQ-014`, `ADR-007`)：
  - 新增 `lody workspace list --json` / `lody agent-config list --json` 异步目录探测与本地缓存（`lody-catalog-cache.json`），实时拉取用户 Lody 工作区内的真实 Workspace、Agent Config 与模型列表（如 Antigravity / Claude Code / Codex 各自全部可用模型）。
  - 解耦 `ExecutionPlan.lodyAgentConfig` 与 `plan.model`，修复设置页「无模型可选」与「Agent Config 重复不同步」问题，并在菜单栏确认卡片同步支持 Lody Agent + 模型两级联动与分 Agent 记忆默认模型。
  - 修复非交互子进程 `npx` 缺 `-y` 的潜在失败问题，并通过官方 `lody session create` 参数透传 `--agent-config`、`--model`、`--mode`（`plan`/`read-only`）与 `--config-option` 思考强度。
- **设置页表单 Bug、下拉选型与提示词透明化** (`ITER-008`, `REQ-005`, `REQ-011`, `REQ-014`)：
  - 修复 macOS grouped Form 空输入框无边框/无占位符的隐形 Bug，并实现 `AppSettings` 向后兼容 JSON 解码（升级不丢旧配置）。
  - 补齐「默认模型」联动下拉选择，并将 Lody「默认 Agent Config」改为原生下拉选择（保留自定义选项）。
  - 修复 Lody / 原生后台会话误注入 JSON Schema 约束的问题（自动改输出人类可读 Markdown）；开放提示词注入总开关、设置页内联编辑任务模板，以及确认画布「预览提示词」。

### Added
- **M4 团队分发套件与多模型会诊** (`ITER-007`, `TASK-016`, `TASK-017`, `REQ-010`, `REQ-011`)：
  - 新增 `CouncilSynthesizer` 与折叠式双模型会诊 UI：支持在同一隔离只读 Worktree 内并行跑 2 个引擎/模型，交叉识别 `±3` 行共识问题并自动提权。
  - 新增原生 macOS 图标生成器 `scripts/generate-icon.swift` 与 `Resources/AppIcon.icns`，升级 `package-app.sh` 支持 Universal Binary（`UNIVERSAL=1`），新增 `scripts/package-dmg.sh`（`make dmg`）、Homebrew Cask 模板 `packaging/homebrew/Casks/collabdock.rb` 与设置页团队配置包一键导入导出。
- **M2/M3 端到端全链路闭环** (`ITER-005`, `TASK-010..013`, `TASK-015`)：
  - 新增 `RepoScanner` 与 `WorktreeManager`：自动映射本地 Git 仓库或按需浅克隆，在隔离 detached worktree 中只读审查并计算 Diff，零污染当前开发分支。
  - 新增 `AgentStreamParser` 与 `AgentSessionRunner`：打通 `claude` / `codex` / `agy` / `lody` 真实流式子进程、强制剥离 GitHub 写 Token 环境变量、支持菜单栏实时中止与双驱动唤起。
  - 新增 `GitHubReviewFormatter` 并完成 `GitHubConnector.deliver`：自动落盘本地 Markdown 报告、按 Diff Hunk 校验行号（越界自动降级 Summary）、默认提交仅本人可见的 GitHub Pending Review 草稿并支持 `suggestion` 代码块。
  - 新增 `SystemIntegrationService`：集成 macOS 原生 `UNUserNotificationCenter` 通知点击直达、`SMAppService` 开机自启、本地报告打开与一键接管原会话（Lody Deep Link / Terminal `attach`/`--resume`）。
- **Lody.ai 一等集成** (`ITER-004`, `ADR-007`, `REQ-014`, `TASK-020`)：新增 `Lody (lody.ai)` 执行与会话编排目标，支持本机 `lody` / `Lody.app` / `npx lody` 探测、`lody session create --json` 命令构造、`lody://session/<id>` Deep Link 与四引擎原生确认界面。
- **M1 核心引擎闭环** (`ITER-003`, `ADR-006`, `TASK-004..009`)：
  - 新增 `EnvironmentDetector`：补全 GUI `PATH`，实时探测本机 `git`/`gh`/`claude`/`codex`/`agy` 版本与路径、自动解析 `gh auth status` 账号与权限范围，并动态拉取 `agy models` 列表。
  - 新增 `GitHubConnector`：实现 `GET /notifications` 304 零配额条件轮询（`If-Modified-Since` + `X-Poll-Interval`），并在缺少 `notifications` scope 时自动降级至 Search API（`review-requested:@me` + `mentions:@me`）。
  - 新增 `SQLiteTaskStore`（macOS 内置 SQLite3 WAL）与 `SettingsStore`（配置自动落盘 + 团队配置包 JSON 导出）。
  - 新增 `AgentExecutionDriver` / `ExecutionLaunchMode` 双驱动抽象（`ADR-006`），支持托管持久化执行与原生后台会话派发（如 `claude --bg`）。
- **M0 立项与项目管理体系** (`TASK-001`)：建立 `pm/` 六阶段可追溯软件开发目录（调研、PRD、UX 规范、架构与 ADR-001~006、Roadmap/Backlog/追溯矩阵、迭代日志与团队分发 SOP）。
- **核心引擎首批可测模块** (`TASK-002`, `TASK-003`)：`TriggerRuleEngine`、`AgentCommandBuilder`、`DiffLineValidator` 及 `.app` 打包脚本。

### Changed
- **GitHub 零配额 304 快速通道与限流退避** (`ITER-006`, `REQ-002`, `ADR-002`)：304 响应跳过常规 Search（仅 15 分钟低频对齐）、新增 PR `updated_at` 指纹缓存跳过重复水合、缺 `notifications` scope 时自动免撞 403 并降频至 180s、解析 `X-RateLimit-*` 与 `Retry-After` 自动退避并在设置页实时展示剩余配额。
- **品牌升级为 CollabDock 与四柱可插拔架构重构** (`ITER-002`, `ADR-005`, `REQ-013`)：迁移至 `CollabDock`（`CollabDockCore` / `CollabDockApp`），抽象 `CollaborationConnector`、强类型 `CollaborationPayload`、通用作用域规则与双模态 Schema。
- **菜单栏 UI 全面重设计** (`ITER-001`, `REQ-004`, `REQ-005`)：对标 CodexBar / Magpie / Linear / macOS Tahoe Liquid Glass，引入 `DesignSystem.swift`、自适应收件箱、Control Center 二级推入确认画布、三宫格引擎瓷砖、无框单箭头参数菜单、黑白高对比主 CTA 与 DEBUG 离屏视觉快照工具。
