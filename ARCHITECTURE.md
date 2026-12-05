# Zivvi 软件架构

Zivvi 负责项目、会话、状态编排及用户交互。接入的本地 ACP Agent 负责其会话内的模型推理与工具执行，模型请求由 Agent 交给其配置的服务。工作台采用 SwiftUI 和 AppKit 原生实现，当前路径直接连接本地 Agent 进程。使用与配置见 [README](README.md)，界面约定见 [UI/UX 设计](DESIGN.md)。

## 模块与装配

下表列出 [Xcode 工程](Zivvi.xcodeproj/project.pbxproj)中主应用及其随附模块的职责与直接仓库内 target 依赖。

| Target | 职责 | 直接依赖 |
| --- | --- | --- |
| `Zivvi` | App 装配、Features、DesignSystem、本地服务、资源与诊断 | `AgentRuntimeCore`、`OrchestrationCore`、`WorkspacePersistence`、`ACPRuntimeAdapter`、`ProcessSupervision`、`CProcessInspection`、`zivvi-supervisor`、`ACP`（嵌入与签名） |
| [AgentRuntimeCore](Modules/AgentRuntimeCore/) | 中立运行时接口、领域事件、能力、历史模型及 FakeRuntime | — |
| [OrchestrationCore](Modules/OrchestrationCore/) | 工作台和会话控制、草稿、接力及时间线投影 | `AgentRuntimeCore` |
| [WorkspacePersistence](Modules/WorkspacePersistence/) | 使用 SwiftData 实现工作台存储接口 | `OrchestrationCore` |
| [ACPRuntimeAdapter](Modules/ACPRuntimeAdapter/) | 连接和会话端点策略、运行时投影、历史回放、权限与本地客户端服务 | `AgentRuntimeCore`、`ACP`、`ProcessSupervision` |
| [SwiftACP / ACP](Packages/SwiftACP/) | ACP v1 客户端与 wire 模型、JSON-RPC 请求关联、会话路由、可注入完整帧传输及 macOS stdio | — |
| [ProcessSupervision](Modules/ProcessSupervision/) | 受监督 stdio 装配、进程身份、stderr 和清理回执 | `ACP`、`CProcessInspection` |
| [zivvi-supervisor](ZivviSupervisor/) | 内嵌的独立监督进程，监护受管进程组 | `ProcessSupervision`、`CProcessInspection` |
| [CProcessInspection](Modules/CProcessInspection/) | Darwin 进程身份检查 | — |

[AppSettings.bootstrap](Zivvi/App/AppSettings.swift) 组装存储、`WorkspaceController`、运行时工厂与应用级 ACP 连接池。App target 的链接依赖和 Features 层的源码约束分别适用。Features 层边界见 [项目规范](AGENTS.md#工程入口与代码位置)。界面消费领域及编排状态，适配器处理后端协议差异。接入新 Runtime 时按其会话、权限和能力语义核对接口及受影响界面。

## 状态所有权

| 对象 | 所有权与标识 |
| --- | --- |
| 项目和工作目录 | `ProjectRecord` 的稳定 ID 标识项目。用户可重新定位目录，同名目录不会自动合并。会话可使用项目工作区或显式选定的 Worktree，恢复和执行按会话绑定的实际目录核对。未绑定会话可换目录并保留草稿。已绑定会话换目录时在目标目录新建会话并带上草稿及附件。已绑定的 Worktree 不可用时提示原因，阻止执行并保留原绑定。 |
| 本地对话 | `WorkspaceController` 按本地会话 ID 管理项目归属、活动段、草稿和持久化编辑。`SessionController` 管理单个会话的连接、轮次、交互、送达和对话投影。查看对象和执行对象可以不同。 |
| 运行时会话和交接段 | 本地段 ID 标识各段，工作台按段记录保存顺序。本地索引以 `projectID + runtimeID + runtimeSessionID` 核对活跃段和冻结段的来源身份。传输中的执行、审批及事件归属按连接实例、后端 `sessionId`、请求和工具调用标识核对。冻结段保留原来源，本地历史由 Zivvi 按段保留，远端执行上下文由对应 Agent 管理。 |
| 提交和轮次 | 点击发送时固定提交内容与模式，连接期间的新编辑仍是草稿。提交记录的本地 ID 用于核对送达，轮次投影表达运行结果。运行时接受提交与轮次完成分别判断。 |

启动、发送、关闭和接力等关键控制操作按会话协调。停止和审批回复各有状态约束，运行期间可以继续编辑草稿。不同手动会话可并行，同目录会话可看到彼此写入的文件。工具改动归属依据已记录的轮次与来源，当前 Git 状态单独呈现，归属不全时标记覆盖范围。 [状态模型](Modules/OrchestrationCore/WorkspaceModels.swift) · [会话控制](Modules/OrchestrationCore/SessionController.swift) · [改动归属](docs/design/session-switch-presentation.md)

## 领域操作与历史所有权

以下是落实[产品规范](PRODUCT.md)的目标契约。当前会话与存储行为见[状态所有权](#状态所有权)及[交接、存储与恢复](#交接存储与恢复)。可信任务核心通过 `WorkspaceController.tasks` 提供领域命令、已提交投影和幂等回执。任务与工作历史共用持久化事务边界。状态转换、授权与证据见[可信任务领域契约](docs/design/task-management.md)。会话级 MCP、内置 Skill 和 Dashboard 的提交边界见[任务工作区集成契约](docs/design/task-workspace-integration.md)。根会话标签的只读地址、精确读取与父子关系解析见[会话关联与双向导航](docs/design/work-history-navigation.md)。建议意图、受限创建及重启后核对原回执见[主动式工作引导](docs/design/proactive-guidance.md)。按目标恢复当前事实、读取有界历史及给新实例重新授权见[任务工作上下文与接续](docs/design/task-work-continuity.md)。

- **入口与职责。** 工作状态由领域服务维护。界面和 Agent 工具经同一服务查询和变更，遵循同一权限、规则与存储契约。Skill 指导 Agent 选择操作；工具不得绕过服务直接写库。MCP 等协议只负责适配，自研 Runtime 也可调用领域接口。SwiftACP 保持业务中立。任务管理记录工作状态，编排决定如何推进，Runtime 负责执行。
- **身份与授权。** 宿主 MUST 绑定调用主体、来源会话和授权范围；自报 ID 不得作为身份凭据。传输配置、运行时能力、业务授权分别校验。敏感操作沿用[执行权限与本地服务](#执行权限与本地服务)。工具接口的校验无法隔离同一 macOS 用户的任意进程。
- **变更与回执。** 每次变更 MUST 核对目标、授权、当前版本、合法转换及适用验收条件。按影响范围将数据、变更来源和回执纳入可恢复的事务，使用稳定操作标识处理并发与幂等重试。过期意图重新核对。仅在持久化成功后发布已提交状态，区分拒绝、冲突和结果未知。写入失败、能力不足、中断和迟到事件须保留可核对的状态；结果未知的副作用先核对再决定是否重试。
- **可信度。** 业务生命周期、实际执行、验收和待处理信号分别记录。一轮执行成功不能证明任务已验收。区分 Runtime 观测、Agent 汇报和用户确认，记录证据覆盖范围及已知失效。自然语言声明不得直接触发状态转换，缺失的事件、子会话或消息锚点不得补造。
- **自主历史。** Zivvi 使用稳定本地身份引用会话、段及实际观测到的子会话，保留与各自 Runtime 身份的映射。项目、任务、阶段、关联、决策、验收与变更记录归工作空间。按保留策略保存已接收的消息、工具结果、执行记录、可用附件及工作快照和证据引用。已保存内容须离线可读，并标明截断、缺失和已知覆盖范围。Runtime 私有推理、未暴露数据与连接上下文由对应 Runtime 管理。
- **保留与删除。** 按用户指定的删除对象及范围处理本地副本、远端历史和引用，遵循[接力规格的删除语义](docs/design/session-agent-handoff.md#3-历史归属与存储)。不得持久化认证密钥、活跃审批授权或不应保留的临时推理数据。活动段和已观测子会话遵循[自主工作历史契约](docs/design/session-work-history.md)。

## ACP 连接与会话

[连接与多会话契约](docs/design/acp-shared-connection.md)维护启动配置维度、预连接、握手能力、独立进程回退、认证、重连、历史及 `session/close` 的详细规则。预连接只启动和握手。新会话需要已启用的 Agent。已有会话保留原绑定，Agent 不可用时提示用户处理。运行时能力按具体 Agent 和连接启用。`RuntimeCapability` 包含测试运行时可实现的通用能力，当前 ACP 适配器未提供 `queuedPrompts`。 [运行时接口](Modules/AgentRuntimeCore/Runtime.swift) · [连接池](Modules/ACPRuntimeAdapter/ACPConnectionPool.swift) · [运行控制](docs/design/session-run-timeline.md#运行控制)

设置页通过 AppSettings 协调设置写入、受监督握手、认证控制和模型缓存。目录和本机发现只读取数据。用户批准真实执行目标后，添加和主动检查通过独立进程完成握手。实际会话建立、显式模型探测或用户选择的接入检查提供范围明确的可用性证据。接入检查在没有关闭会话能力时仅完成握手。创建检查会话后，收到关闭回执才标记可用。证据按配置版本关联，认证、登出和启动配置变化使相应证据失效。停用撤销新会话接入，已绑定端点按现有规则释放。 [智能体设置设计](docs/design/provider-settings.md)

添加认证可开放尚未持久化的配置，沿用已确认的程序身份、独立控制连接、关闭的客户端权限及终端确认。AppSettings 复用认证事务、控制连接清理和请求取消。SwiftACP 仍负责协议建模。稍后登录的配置保留启用意图，暂不进入新会话默认回退。完成状态写入与配置及认证修改互斥，保存仍绑定验证时的可执行身份。凭据和进程间的认证状态由智能体管理。 [连接与认证](docs/design/acp-shared-connection.md)

SwiftACP 按精确的 `sessionId` 字节和 JSON-RPC ID 路由会话事件及请求，早到事件有界暂存。Host 串行派发并控制绑定时机，负责打开、关闭、退役和待核对状态。历史回放、迟到事件与实时执行按会话、实例及读取代际核对。普通停止取消当前轮，终态按原轮次结果确认。停止等待超时后，当前连接收到同一轮的最终回执时才恢复交互请求的处理。 [协议路由](Packages/SwiftACP/Sources/ACP/ACPSessionRouter.swift) · [宿主派发](Modules/ACPRuntimeAdapter/ACPSharedHost.swift)

协议引擎按接收序号处理帧，并将响应直接交给请求等待器。stdio 按 LF 分帧，接收有界并施加反压，写入应用 `F_SETNOSIGPIPE`。共享连接的退役检查覆盖首个成功写入字节。连接关闭时结束未决请求，状态修改结果未知时需要核对，避免自动重试。ProcessSupervision 独立读取 stderr，按实例标记、已观测谱系与进程身份核对受管对象及清理。会话释放、传输结束与监督清理分别确认。 [收发引擎](Packages/SwiftACP/Sources/ACP/JSONRPCConnection.swift) · [进程装配](Modules/ProcessSupervision/JSONRPCProcess.swift) · [监督进程](ZivviSupervisor/SupervisedProcess.swift) · [能力矩阵与迁移](docs/design/swift-acp-sdk.md)

会话建立参数由调用方通过 `ACPConfiguration.sessionSetup` 提供，随会话段在进程内重连时重发。跨 App 重启由调用方重新提供参数。系统提示词正文仅用于会话建立请求。导入历史时持久化用户确认的附加工作目录，恢复时按当前连接的能力重发完整列表。额外目录经能力校验后加入该会话的客户端服务根集合。

`session/load` 响应按接收序号划定回放边界。压缩记录在首次出现的位置原位更新。实时通知只在会话界面展示。子会话由 Agent 在根会话下登记，消息、工具、计划、用量和审批按子会话归属。回放中的状态和能力不启用控制。断线后保留可见内容，活动状态标为未确认。子会话的文件和终端服务同时受其工作目录范围和宿主明确授权的根集合约束。

执行模式优先读会话配置，传统模式作为缺少配置列表时的兼容入口。斜杠命令候选由当前根会话维护并随连接失效。用户可在首次发送前按需建立会话，查看执行模式和命令。根会话保留 Agent 推送的标题和活动时间，本地手动命名优先显示。Elicitation 在派发前校验连接通告的模式，URL 完成通知由连接层按原请求归属投递。 [ACP v1 能力矩阵](docs/design/swift-acp-sdk.md#acp-v1-能力矩阵)

## 交接、存储与恢复

用户手动接力时，Zivvi 在同一对话中冻结旧段并设置下一段 Agent。目标 Agent 在原工作目录创建独立运行时会话，首条实际发送按用户确认携带交接资料。选择「不携带历史」时只发用户原文及本轮附件。模型切换使用当前 Agent，接力转移下一段执行权。历史归属、有限上下文、切换顺序和失败恢复以[会话接力契约](docs/design/session-agent-handoff.md#3-历史归属与存储)及其[切换事务](docs/design/session-agent-handoff.md#5-切换事务与恢复)为准。自动委派及 Rust Mini Agent 的旧规划见[历史基线](docs/history/initial-design-2026-11-18.md)。

[SwiftDataWorkspaceStore](Modules/WorkspacePersistence/SwiftDataWorkspaceStore.swift) 通过 actor 管理工作台元数据、历史消息、来源映射和轮次。活动段与冻结段共享同一份本地历史，按流和顺序分页。回放受 Runtime 能力约束，不能替换已提交历史。身份、覆盖范围、附件、写入与恢复见[自主工作历史契约](docs/design/session-work-history.md)。

普通编辑约 250 ms 合并保存。发送前须保存关联标识与提交意图，写入失败时保留内存草稿并阻止新任务。工作台存储读取失败时阻止执行并保留原数据库，禁止自动重建或覆盖。崩溃或重启后恢复可确认的历史与已保存草稿。未决提交保留为待核对，等待可确认的回执、历史关联或用户处置。相同文本不能单独作为执行证据。恢复过程禁止自动重启推理、重发未知提交或执行旧队列。本地格式变更遵循[开发版兼容性策略](AGENTS.md#正式发布前的兼容性)。 [工作台读写与发送](Modules/OrchestrationCore/WorkspaceController.swift) · [重试与确认](docs/design/session-run-timeline.md#失败后重试)

工作台数据库、剪贴板图片与隔离目录见 [本地数据与恢复](README.md#本地数据与恢复)。

## 执行权限与本地服务

- Agent 负责认证。客户端文件读写与终端能力按 Agent 配置，默认关闭。启用后，会话的[客户端服务](Modules/ACPRuntimeAdapter/ACPClientServices.swift)按能力和请求归属处理。文件访问限于该会话授权的根集合，写入受保护的项目配置或执行入口须经确认。终端启动时校验工作目录，命令按当前 macOS 用户权限运行。工作台的权限响应只适用于该次请求和执行实例，失效的请求不能再次授权。后端执行侧约束须按实际 Agent 验证。 [文件访问边界](Modules/ACPRuntimeAdapter/ACPProjectFiles.swift) · [审批协议与验收](docs/design/tool-approval-dialog/README.md#实施与验收)
- 受管范围限于可核对身份的同用户进程。当前 App target 禁用了 App Sandbox。App Sandbox、不同签名及公开分发环境需要各自复验。浏览历史不触发推理，也不授权执行。 [工程设置](Zivvi.xcodeproj/project.pbxproj) · [初版监督验收边界](docs/reports/pi-rpc-compatibility/SUPERVISION.md)
- 禁止在会话、草稿或日志中保存明文密钥。诊断日志须默认过滤 API Key、Authorization Header 等敏感信息，与用户主动查看的会话历史分开，禁止直接记录完整 Prompt、草稿或工具输出。日志脱敏的全路径覆盖仍待核对。工程证据按[项目验证规则](AGENTS.md#构建与验证)留存。
- [项目文件读写](Zivvi/Services/ProjectFilesReader.swift)校验项目根目录、打开目标和保存 revision。保存遇到外部变更时走冲突处理。对应界面见[项目文件与编辑区](docs/design/project-file-preview.md#工作台-20)。
- 自动会话标题按确认接收的首条正文触发，认证、回退和工具边界见[常用设置](README.md#常用设置)。[账户额度读取](docs/design/antigravity-quota.md#读取与更新)与会话用量分开。会话内的累计 Token、估算费用和上下文占用分别表达，缺失的数据按未知或不可用处理。

## 投影与验证

协议事件按身份和接收顺序处理。界面可合并更新，影响状态的事件仍需保留。会话投影、Markdown 解析和原生渲染分开管理，长历史按需加载，缓存有界。流式显示和交互验收见 [Markdown 排版](docs/design/markdown-rendering/typography-profiles.md#phase-3--流式与性能)及 [UI/UX 设计](DESIGN.md#视觉与交互验收)。

[工程验证](Verification/README.md)提供逻辑用例、FakeRuntime 投影基线和合成 ACP 探针。涉及具体 Agent 的兼容结论应记录后端版本、协议版本与通过场景。涉及原生交互和性能的结论按实际候选及测量条件记录。历史证据和阶段范围见 [README](README.md#历史验收报告)及[初版设计](docs/history/initial-design-2026-11-18.md)。

### 历史契约待核对

初版要求首次激活未知仓库前展示工作目录与实际执行权限风险。当前源码审查确认了目录与客户端权限校验，首次执行提示的实现及适用范围仍待核对。 [初版安全约定](docs/history/initial-design-2026-11-18.md#73-认证日志与风险呈现)
