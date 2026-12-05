# Zivvi

Zivvi 是面向个人的原生 macOS 智能体工作空间。当前工作台通过 ACP 连接本地编程智能体，支持多项目、并行会话、Worktree、工具审批和历史浏览。

## 本地运行

- 构建需要 macOS 27 或更高版本、Xcode 27 和 Swift 6。当前验证环境为 Apple Silicon（arm64）。
- 真实会话需要至少一个已安装的 ACP 智能体。可执行文件、启动参数和认证由对应智能体管理。
- Python 3 用于验证工具和测试夹具。

用 Xcode 打开 `Zivvi.xcodeproj`，选择 `Zivvi` scheme，按 ⌘R 构建并运行。工程采用本地 ad-hoc 签名，并内嵌运行时框架和独立监督进程 `zivvi-supervisor`。也可以在仓库根目录运行下列命令。

```sh
xcodebuild -project Zivvi.xcodeproj -scheme Zivvi -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/Zivvi.app
```

构建 Release 时将 `-configuration Debug` 改为 `-configuration Release`，打开 `build/Build/Products/Release/Zivvi.app`。

首次启动时，在「设置 → 智能体」添加并启用本机 ACP 智能体。打开项目后即可新建会话。首次发送、查询执行模式或查找斜杠命令时，会话按需连接。也可以从侧栏或 ⌘N 进入配置。

## 使用工作台

### 会话和工作目录

手动会话可并行运行，没有固定会话额度。每个会话独立处理消息、工具审批和停止操作。切换查看对象时，后台任务继续执行。可从侧栏、后台运行横幅或 macOS 菜单栏返回会话。菜单栏显示运行、待审批和未读完成的数量。

输入栏的工作区选择器默认使用项目工作区，也可选已有 Worktree，或指定基准提交、分支和路径新建 Worktree。首次发送前可在原会话切换目录并保留草稿。会话与工作目录绑定后，换目录会在目标目录新建会话并带上草稿。同目录会话共享文件，同时改代码时可使用不同 Worktree。

Zivvi 在启动后为已启用的 ACP Agent 建立连接。支持 `session/close` 的 ACP v1 Agent 通过同一条常驻连接并行处理多个项目和 Worktree 的会话，导入和删除 Agent 历史也走这条连接。普通会话空闲时保持打开。会话标签显示会话状态，智能体设置显示 Agent 连接状态。归档、切换 Agent、删除和退出时会清理相关会话。受管进程清理未确认时，受影响会话暂停新的执行。[连接与会话设计](docs/design/acp-shared-connection.md)

侧栏按项目组织会话、文件和 Git 视图，已完成的会话集中显示在「已完成」区。侧栏支持搜索、项目筛选、刷新和标记处理状态。窗口底部的全局状态栏提供 Codex 额度入口，可在「设置 → 通用 → 额度」开启 Antigravity。可用服务显示额度明细并提供手动刷新。会话用量独立显示累计 Token、估算费用和上下文占用。无法估算的费用会标为不可用。

### 任务、阶段与接续

通过全局任务入口打开任务标签。任务视图按状态分组，项目视图按项目分组；点击任务可查看阶段、执行记录、验收和关联历史。临时讨论可以直接使用会话。支持任务工具的 Agent 可在用户授权后读取或更新指定任务或阶段，Dashboard 根据已提交结果刷新。

接续任务时，从任务或阶段选择继续工作，核对目标 Agent、实际工作目录和要携带的资料。可新建会话，也可在原会话切换 Agent；完成准备后由用户发送首条消息。新 Agent 的任务工具需要针对新段独立授权。草稿、旧段和已保存的来源仍可查看。此前确认的计划有变化时，重新审阅后再继续。[工作连续性契约](docs/design/task-work-continuity.md) · [验收能力与边界](docs/reports/task-workspace-acceptance.md)

### 执行模式与审批

输入栏显示智能体提供的执行模式。在「智能体与模型」中可调整会话提供的其他配置选项。工具审批使用智能体返回的选项。文件读写和终端等客户端权限按智能体配置，默认关闭。

### 输入与对话

- 默认按 ⌘ Return 发送，Return 或 ⇧ Return 换行，⌘. 停止。可在「设置 → 通用 → 输入与对话」选择 Return 发送。运行中可编辑下一条草稿，本轮结束后再发送。停止会请求智能体取消当前回合，已完成的文件写入会保留。
- 输入栏支持添加文件、从剪贴板粘贴图片、从 Finder 粘贴视频文件。图片和视频可显示缩略图。附件以文件路径随消息发送，引用的视频留在原位置。
- 对话支持流式 Markdown、列表、表格、可复制的代码块和原生文本选择，提供消息复制、用户消息重编辑、右侧消息导航和「回到最新」。切回会话时会恢复窗口内的阅读位置。
- 同一轮中连续的工具调用自动成组，默认折叠。展开后可检查参数和输出。只有一项时，该工具行就是组标题。等待模型输出且没有可展开的思考内容时，显示「等待回复」。有思考内容时，可展开「思考中」查看。模型调用失败时，可以确认后重试上一条消息。
- 在项目侧栏切到「文件」浏览项目目录，或切到「Git」查看变更和提交。选择条目后在右侧编辑区打开标签。按 ⌥⌘B 可收起或展开编辑区。编辑区支持带行号的文本编辑和保存，Markdown 默认以格式预览打开，可切换到编辑模式。编辑区工具栏提供文件刷新和外部打开，外部应用由「设置 → 通用」的文件打开方式决定。 [项目文件与编辑区](docs/design/project-file-preview.md#工作台-20)
- 对话内文件链接优先在编辑区打开。若编辑区无法打开文件，会按外部打开设置尝试。链接可用 `#L42` 或 `:42` 指定行号，支持该能力的编辑器会跳转到对应行。

### 常用设置

点击全局状态栏的齿轮或按 ⌘, 打开设置。

| 位置 | 用途 |
| --- | --- |
| 通用 | 管理通知、界面语言、字体、文件打开方式、发送快捷键、Antigravity 额度和会话标题。 |
| 项目 | 管理显示名称和工作目录，查看项目规则和 Skills 的来源。 |
| 智能体 | 添加或启用 ACP 智能体，检查连接、登录和配置模型。 |
| 已归档 | 查看、打开或取消归档会话。 |

在「设置 → 通用 → 会话标题」可设置所有项目的命名规则，选择自动、指定模型或关闭模型生成。默认自动使用「智能体」列表中首个可独立生成标题的配置，优先使用为该智能体保存的默认模型。新会话先使用首条消息或附件名称。智能体确认收到首条正文后，Zivvi 将完整正文和命名规则交给标题模型生成一次。纯附件、历史恢复和手动命名保留各自的标题。模型不可用时保留首条消息标题。

目前可独立生成标题的配置为 Claude Agent ACP 0.88 起的 0.x 版本，搭配 Claude Code 2.1.293 或更新版本，并配置 Claude API Key 或受支持的云服务认证。仅有 Claude 订阅登录时使用首条消息标题。标题进程使用 Claude Code 的 bare 模式，关闭工具和会话写入。 [Claude Code bare 模式](https://code.claude.com/docs/en/headless#start-faster-with-bare-mode)

在「设置 → 智能体」点击「添加智能体…」，按名称或 ID 搜索官方 ACP Registry。选择目录条目后会自动检测本地程序，也可手动指定程序和参数。确认执行目标后点击「添加智能体」，确认启动信息并通过 ACP 握手后保存。握手通过表示连接正常，可用性由后续实际操作确认。目录不可用时可重试或转为手动添加。模型需要从设置页主动读取，界面显示探测会话的读取时间。 [ACP Registry](https://agentclientprotocol.com/get-started/registry)

需要认证时选择「登录…」，再根据智能体提供的方式继续。终端登录会要求核对程序、参数及环境覆盖。智能体声明支持登出时，连接标签的更多菜单提供「登出…」。

文件打开方式支持系统默认、Xcode、Visual Studio Code 和自定义命令。自定义命令可填 `code -g {path}:{line}`。应用会替换路径和行号，`{path}` 自带 shell 引号，无行号时自动省略 `:{line}`。编辑器不可用或命令失败时，会尝试系统默认应用，需要时在 Finder 中显示文件。

在「设置 → 项目」底部可删除项目。请先结束该项目的任务并处理待核对的提交。确认删除后，Zivvi 会关闭仍打开的空闲会话。若无法确认关闭，删除会中止。删除会清除 Zivvi 内的项目设置、会话条目和草稿。磁盘上的项目文件、Worktree 和智能体历史保留。

每个 ACP 智能体可以独立设置普通环境变量和工具搜索目录。认证由智能体管理。只从环境变量读取 API Key 的智能体需要从 Zivvi 的外部启动环境获取 Key。

⌘O 打开项目，⌘N 新建会话，⌘L 聚焦输入，⌘B 切换侧栏，⌘+ / ⌘- / ⌘0 调整字号，⌃⌘F 切换全屏。⇧⌘M 打开「智能体与模型」，可从当前智能体的收藏或全部可见模型选取模型及推理档位。⇧⌘U 查看或关闭会话用量。仅有一个执行会话时，可用 ⇧⌘R 返回。空闲时按住或连按两次 ⌘Q 退出，有活跃任务时弹出退出确认。

## 本地数据与恢复

- Zivvi 默认将工作台数据存放于 `~/Library/Application Support/Zivvi/`。`Workspace-v2/workspace.store` 保存工作台索引、草稿、配置、发送状态与自主会话历史（SwiftData），`Pasted Images/` 保存剪贴板图片。指定 `--state-dir <dir>` 时，使用 `<dir>/Workspace-v2/workspace.store` 和 `<dir>/Pasted Images/`。语言、字号、发送快捷键、通知和文件打开方式等偏好由 Zivvi 的应用偏好域保存。普通会话编辑约 250 ms 合并保存，发送前先保存提交状态。强制退出时可能丢失尚未保存的编辑。
- 离线浏览从 Zivvi 读取已保存的根会话、子会话和工具历史。更早的记录可按页读取。有执行需求时才按原智能体能力恢复会话。缺失历史或附件显示实际可用范围。项目文件保留引用，用户提交的外部附件副本存放在数据库旁的 `workspace.store.assets/`。
- 开发版使用独立的 `Workspace-v2/` 数据目录，旧开发库保留在原位置。需重置时，退出应用并确认实际路径，将整个 `Workspace-v2/` 移至备份位置后再启动。新工作区将没有原项目索引、草稿、设置记录、会话与历史附件副本。剪贴板目录、磁盘项目、Git Worktree、外部 Agent 历史和凭据均在重置范围之外。

- 重启后可恢复已保存的草稿和可确认的历史。系统会标记尚未确认的提交，等待用户核对，避免重复发送或重放队列。重新定位项目后可以继续查看原历史，在新目录执行时需新建会话。

## 开发与验证

共享 scheme 包含 `ZivviTests` 和 `ProcessSupervisionTests`。全量测试包括原生窗口用例，执行前按[项目规范](AGENTS.md#构建与验证)确认授权。以下命令仅选取额度解析和投影的逻辑用例。

```sh
Scripts/run-isolated-verify.sh --scheme Zivvi --action test \
  --only-testing ZivviTests/Workbench20Tests/testAntigravityQuotaParsingAndMultiPeriodLowestMetric
```

[SwiftACP](Packages/SwiftACP/README.md) 与 Zivvi 共用仓库，通过 Xcode 本地 Swift Package 使用。SDK 可独立构建和测试。

合成 ACP 集成验证可运行 `Scripts/run-isolated-verify.sh --tool acp-compat-probe -- --suite fake`。更多用法见[验证工具说明](Verification/README.md)及[诊断隔离配置](Verification/README.md#隔离验证操作)。

## 设计与报告

- [产品定位与长期原则](PRODUCT.md) · [UI/UX 设计与专项规格](DESIGN.md) · [设计令牌](DESIGN_TOKEN.md) · [软件架构与技术契约](ARCHITECTURE.md)
- [应用图标](docs/design/app-icon/README.md) · [第三方资源声明](THIRD-PARTY-NOTICES.md)

### 历史验收报告

- [初版设计及历史阶段规划](docs/history/initial-design-2026-11-18.md) · [设计系统候选验收 · 2026-11-26](docs/reports/design-system-20261126.md)
- [Pi 协议与进程监督](docs/reports/pi-rpc-compatibility/SUPERVISION.md) · [运行时集成](docs/reports/runtime-integration/REPORT.md) · [工作台恢复](docs/reports/workspace-recovery/REPORT.md)
- [原生交互](docs/reports/interaction-performance/REPORT.md) · [性能验收](docs/reports/interaction-performance/PERFORMANCE.md) · [领域投影基线](docs/reports/runtime-integration/PERFORMANCE.md)
