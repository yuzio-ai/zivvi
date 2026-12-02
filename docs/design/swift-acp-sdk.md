# SwiftACP 架构审查与实施计划

审查对象为 2026-11-28 提案全文，以及 Zivvi `main` 当前工作树。提案以 `28f2506` 为基线。审查开始时本地为 `8db172f`，工程基线随后取自 `1a45f2d`。远端 `main` 核对为 `28f2506`。实施保留了同一工作树内的其他改动。已批准的共享连接、客户端授权及待核对结果以 [共享连接契约](acp-shared-connection.md) 和 [总体架构](../../ARCHITECTURE.md) 为准。

## 审查结论

| 优先级 | 发现 | 实施决定 |
| --- | --- | --- |
| 高 | 退役准入与第一次成功写入在同一个同步临界区内。把检查放在异步发送之前会留下竞态。 | 传输提供帧写入和首字节准入钩子。保留 nonblocking POSIX 写入、串行写与 close。SDK 提供异步等待并允许宿主同步提交。 |
| 高 | 响应有独立投递路径，历史与配置仍依赖帧接收序号和宿主的 drain 屏障。旧 `inboundStream()` 会把有界队列转移到默认无界流。 | 保留接收序号、队列上限和响应分流。消费者按需拉取或批量 drain。已读到的响应绕过队列，消费者停止排空时仍会阻止读到后续帧。 |
| 高 | 传输结束和监督清理凭据具有独立生命周期。关闭一个会话还须核对该会话的客户端终端。 | SDK 结束未决请求。`ProcessSupervision` 持有进程身份、stderr 与监督回执，Adapter 持有受影响端点、终端及持久化清理记录。 |
| 高 | Host 的绑定、早到缓存、请求到端点映射与开会话串行、未知创建、退役策略交织。 | SDK 提供单份协议路由表，使用 UTF-8 字节键并保留有界缓存。Host 在现有锁与生命周期下控制绑定和清除。 |
| 中 | `RPCProcess` 仍用于 Codex 配额与原生命令标题，`ProbeError` 也用于独立监督器。 | 复用 LF 分帧，保留通用进程调用方及其错误。SDK 定义协议错误、请求与独立 transport 接口。 |
| 中 | 多个 Xcode 可执行文件和 framework 消费同一协议类型。Manifest 中的语言工具版本与最低部署版本是不同约束。 | 显式采用单个动态 `ACP` library 产品，以相对路径接入直接消费者。自动链接会随 scheme 选择不同结果，在共用构建目录时已实测产生两份 ACP 类型。Swift tools version 为 6.0。SDK 的最低声明为 macOS 13，取自所用 API（含 `ContinuousClock`），App 保持自己的部署版本。 |
| 中 | wire 类型、运行时投影和宿主安全策略有不同的职责。 | SDK 解析 JSON-RPC 2.0 信封和 ACP v1 配置；运行时模型投影、显示占位、图片预算、HTTPS 规则、目录访问与审批由 Adapter 处理。 |

## 依赖与迁移边界

```text
Zivvi / OrchestrationCore -> AgentRuntimeCore
Zivvi App 打包 -> ACP（嵌入与签名）
Zivvi 装配 -> ACPRuntimeAdapter -> AgentRuntimeCore
                               -> ACP（连接、wire 模型、会话及请求路由）
                               -> ProcessSupervision（受监督 stdio、进程、回执）
ProcessSupervision -> ACP（完整帧 Transport 与 LF 分帧）
                   -> CProcessInspection
zivvi-supervisor -> ProcessSupervision / CProcessInspection
ACP -> Swift 标准库 / Foundation / Darwin（macOS stdio）
```

依赖图表示编译和链接方向。运行时由 `ProcessSupervision` 启动随宿主分发的 `zivvi-supervisor`。现有多 scheme 构建统一使用一个动态 ACP framework，因此 App 需随产物嵌入并签名该 framework。

`Packages/SwiftACP/` 包含 Manifest、协议实现、SDK 使用说明与独立测试。`Modules/ProcessSupervision/JSONRPCProcess.swift` 保留生产 stdio 和监督装配。`RPCProcess.swift` 复用 LF 分帧。`Modules/ACPRuntimeAdapter/` 保留端点、池、恢复、运行时投影和本地服务。Xcode 工程、合成探针及工程测试使用本地库。工程文档同步更新架构、构建入口和兼容边界。

## 分阶段验收

| 阶段 | 工作 | 验收门槛 |
| --- | --- | --- |
| P0 | 核对工作树、依赖、现有回归及 ACP v1 / JSON-RPC / SwiftPM 官方资料 | 输出差异、迁移边界及能力矩阵。记录授权范围内的基线结果。 |
| P1 | 建立独立包，迁移 wire 分类、ID 与 ACP 模型，保留 Adapter 投影 | Swift 6 编译，独立测试与仅 `import ACP` 的消费者通过。无产品依赖。 |
| P2 | 抽取连接引擎和 LF 分帧，接入现有受监督 stdio | SDK 注入测试验证顺序、背压、并发、取消和 EOF。真实 Pipe 进程测试验证关闭升级及错误路径。 |
| P3 | 迁移初始化、会话请求与路由，保留 Host/Pool 和权限策略 | SDK 验证单次握手、A/B 能力和消息隔离。Zivvi 回归验证退役准入、未知结果、认证、历史、权限、文件、终端和交接。 |
| P4 | 构建与复查依赖，运行合成探针和工程回归，更新文档 | 隔离构建与所选测试通过，合成 ACP 和 FakeRuntime 探针通过。复查安全不变量、diff、链接及验证产物。运行范围与剩余项可复核。 |

## ACP v1 能力矩阵

| 接口 | 规范地位与前提 | Zivvi 和 SDK 覆盖 | 验证入口 |
| --- | --- | --- | --- |
| `initialize` | 基础握手，通告最高支持版本。省略的能力视为不支持。 | 每条连接一次握手，接受 v1。Zivvi 根据实际客户端服务构造通告。 | SDK 握手、错误版本，合成 Agent 版本探针 |
| 标准错误 | 失败应答携带 `code`、`message` 及可选 `data`。`-32800` 可用于应答已取消的请求。 [错误规范](https://agentclientprotocol.com/protocol/v1/error) | SDK 保留错误字段并提供取消应答。Zivvi 用于文件写入审批取消及终端等待取消。 | SDK 错误字段和 ID，Zivvi 合成取消用例 |
| 扩展方法与 `_meta` | 扩展方法使用 `_` 前缀，扩展能力通过能力对象的 `_meta` 通告。 [扩展规范](https://agentclientprotocol.com/protocol/v1/extensibility) | SDK 保留 `initialize` 响应顶层 `_meta` 和完整 Agent 能力对象。Zivvi 对未知扩展请求回复 `-32601`，忽略未知扩展通知。 | SDK 握手与扩展帧，Zivvi 独立和共享连接 |
| `session/new`、`session/prompt`、`session/update` | 基础会话、富内容、消息与思考分片。 | SDK 在提交前校验全部内容及握手能力，并提供类型化分片。Zivvi 按会话、消息类别和 ID 的 UTF-8 字节归并，保留首条分片的时间线位置。 | SDK 能力门控、零发帧、双会话交错及分片投影 |
| `tool_call`、`tool_call_update` | 支持位置、常规内容、Diff、终端和会话引用。 | SDK 应用 v1 字段补丁，Zivvi 的实时、回放和审批入口使用同一协议模型。终端和会话引用按已有归属核对。 | SDK 数组替换、清空及未知值，Zivvi 工具与审批目标更新 |
| `session/cancel`、`$/cancel_request` | 前者取消会话当前轮并由原 Prompt 返回终态。后者按请求 ID 取消一个请求。 | SDK 的托管模式结算目标轮次的待审批，并按原始 ID 取消单个入站请求。Zivvi 关闭对应交互，等待原轮次结算并处理结果未知。 | SDK 请求取消和迟到响应，Zivvi 停止、审批取消、退役 |
| `authenticate`、`logout`、终端认证 | 认证按握手通告选择。注销与终端认证有各自能力。 | SDK 建模和编码，Zivvi 负责交互、终端授权、退出确认和换连接。 | Zivvi 认证与替换，合成 Agent 登录和注销 |
| `session/load`、`session/resume` | Load 按 `loadSession` 开启并在回复前回放。Resume 依赖会话能力并直接恢复。 | SDK 按能力构造调用，Zivvi 分离回放与实时输出，并在派发锁内处理响应前的更新。 | Zivvi 回放、历史、会话接力和恢复 |
| `session/list`、`session_info_update` | 列表能力门控。目录筛选和游标可省略。通知中省略字段表示保留，标题和时间戳可显式清空。 | SDK 提供类型化分页和通知补丁。Zivvi 复核项目目录并按现有子会话归属应用标题补丁。 | SDK 游标原样往返和补丁三态，Zivvi 合成分页与通知 |
| `session/delete`、`session/close` | 各自能力门控。两者都将 `-32002` 视为操作成功。 | SDK 提供类型化回执和关闭子树收敛。Zivvi 复用回执校验，维持终端清理与独立回退。 | SDK A/B 隔离，Zivvi 共享连接、独立回退与重复删除 |
| 会话建立的 MCP 参数 | stdio 是基线，HTTP 和 SSE 分别依赖握手通告。 | SDK 类型化描述符和原始 JSON 入口共用发帧前校验。 | SDK 注入传输覆盖三种建立方法及拒绝请求的零发帧 |
| 配置、模式与模型 | `session/set_config_option` 支持 Select 和经能力通告的 Boolean。传统模式使用 `session/set_mode`。 | Zivvi 按接收序号应用配置和模式更新。有有效 `configOptions` 时优先使用完整列表。缺少列表时，执行模式菜单使用传统 `modes`。 | SDK 模式模型和调用，Zivvi 配置优先级、响应和通知排序 |
| Slash Commands | `available_commands_update` 提供命令列表。 | 输入区按根会话补全，选中候选后仍由用户发送。命令作为普通 Prompt 文本传输。 | SDK 列表解析，Zivvi 会话隔离和输入补全 |
| `session/request_permission`、`elicitation/*`、`fs/*`、`terminal/*` | 权限是基础客户端请求。文件、终端及 Elicitation 模式按能力开放。 | SDK 在派发前拒绝未通告的 Elicitation 模式。Zivvi 验证表单和 HTTPS，按连接内的原请求归属投递 URL 完成通知。Zivvi 负责文件授权和受监督终端。 | SDK 能力组合和精确 ID，Zivvi 合成权限和 Elicitation 归属 |
| ACP v1 可选能力 | 初始化能力协商及会话恢复 | SwiftACP 与 Zivvi 支持 Boolean、计划、压缩、实时通知、子会话、额外目录和系统提示词。SDK 客户端能力默认关闭。Zivvi 会话连接通告已接入的五项客户端能力。 [SwiftACP 覆盖表](../../Packages/SwiftACP/README.md#acp-v1-coverage) | 注入传输测试和合成 Agent 工程测试 |

[ACP v1 方法与能力](https://agentclientprotocol.com/protocol/v1/overview) · [v1 Schema](https://agentclientprotocol.com/protocol/v1/schema) · [会话建立与关闭](https://agentclientprotocol.com/protocol/v1/session-setup) · [认证](https://agentclientprotocol.com/protocol/v1/authentication) · [提示轮次](https://agentclientprotocol.com/protocol/v1/prompt-turn) · [请求取消](https://agentclientprotocol.com/protocol/v1/cancellation) · [配置选项](https://agentclientprotocol.com/protocol/v1/session-config-options) · [stdio](https://agentclientprotocol.com/protocol/v1/transports)

七项可选能力交付时通过 34 项 SwiftACP 独立测试、142 项隔离 Xcode 定向测试和 12 项合成兼容性探针。外部 SwiftPM 消费者验证了原 Select setter、新 Boolean setter 和会话建立参数。原生界面验收及真实 Agent 互操作待单独验证。 [工程验证入口](../../Verification/README.md)

子会话恢复后，Zivvi 等待当前连接分别确认工作目录及附加目录，再处理依赖目录的反向请求。显式 `null` 继承父级已确认值，空列表清除附加目录。权限校验使用宿主授权根与子会话范围的交集。写入保护覆盖物理目标所在的全部授权根，目录范围变化时撤销受影响的待审批。终端使用已打开的工作目录描述符，交由监督进程进入该目录。共享会话关闭请求发起后即停止接受该会话树的新操作，关闭业务回执仍取决于 Agent 的响应及本地进程清理结果。

传输结束后，SDK 子会话实时查询返回空值。Zivvi 保留已显示历史和已确认结果，未结束的活动显示为状态未确认。停止请求发出后，Agent 的状态更新确认工作结果。

## 协议约束及风险

- 每个 ACP 帧承载一个带 `jsonrpc: "2.0"` 的 JSON 对象。请求和通知的 `params` 可省略，提供时须为对象或数组。响应必须恰好含有 `result` 或 `error` 之一。解析器接受字符串 ID、本机有符号整数范围内的整数字面量和显式 `null`。带方法的帧省略 `id` 时才识别为通知。错误码使用整数字面量。 [JSON-RPC 2.0](https://www.jsonrpc.org/specification)
- 配置界面按 `configOptions` 展示 Agent 提供的选择。显式空列表清除选择，修改响应缺少可解析列表时报协议错误。 [ACP v1 配置响应](https://agentclientprotocol.com/protocol/v1/session-config-options)
- Adapter 用 ACP 错误码 `-32000` 判定需要认证，登录提示优先采用握手通告的认证方法说明。 [认证检测和提示](../../Modules/ACPRuntimeAdapter/ACPRuntime.swift)
- 早到缓存、待处理请求、入站队列和帧皆有限额。会话 ID 使用记录会随同一常驻连接使用过的唯一 ID 增长，用于阻止错误复用。重绑依靠派发锁、关闭响应和已排空的消息建立边界。若 Agent 在确认关闭后继续发送旧会话消息，v1 更新没有独立的绑定代际可用于识别。
- 根会话和子会话按顺序显示工具图片。每次工具更新最多保留 8 张，单张上限 8 MiB，合计上限 16 MiB。普通消息、会话间消息、压缩摘要及工具音频可保存到用户选择的位置，每条最多保留 8 段和 8 MiB。离线缓存及冻结历史保留音频与工具图片的缺失数量，重新从 Agent 加载历史时可恢复 Agent 返回的媒体正文。
- SwiftPM 路径依赖使用相同 checkout。Xcode 在多处消费者间共享库产物，第三方依赖继续沿用工程锁定。独立发布和最低部署系统的实机验证属于各自的交付范围。 [Apple 本地包集成](https://developer.apple.com/documentation/xcode/editing-a-package-dependency-as-a-local-package) · [Swift PackageDescription](https://docs.swift.org/package-manager/PackageDescription/PackageDescription.html)

## 实施核对

- 将 JSON-RPC ID、消息分类、待请求、回包顺序、取消及有界队列迁入包。从 stdio 提取的写入与 LF 分帧由受监督进程和独立消费者复用。保留旧 RPC 的调用入口供配额、标题与监督使用。
- App 发送保持同步准入和分离等待。SDK 的异步入口在现有待请求限额内调度写入，并在首字节前核对取消。连接终止释放待处理名额，已接收的响应仍可领取。每个请求只登记一个响应等待者。取消和超时按等待令牌核对，写入失败回传给预先登记的回调。显式请求 ID 在同一连接内只使用一次，避免迟到响应结算后续请求。
- 提取 SDK 会话路由及客户端请求格式。建会话尝试结束、重新开始或分离对应端点时清除早到更新。Host 继续以同一派发锁协调会话生命周期、历史、端点和清理。
- Wire 对象从不可变 JSON 快照生成。Zivvi 专属模型投影、诊断提示和敏感操作留在宿主。SDK 默认拒绝未配置的客户端操作。

## 原实施验收记录

SDK 的独立构建、14 个用例和外部 SwiftPM 消费者已通过。最终候选在 macOS 27.2.1 / Xcode 27.2 通过 120 项 Zivvi 工程测试和 12 项合成 ACP 探针，FakeRuntime 连接和清理通过。Debug 和 Release 应用包均已核对实际嵌入的 ACP.framework、动态依赖及签名。覆盖范围包含消息关联、队列背压、首字节取消、共享会话、独立回退、本地授权、认证、历史、接力和监督回执。

对照 `1a45f2d` 的两项认证清理用例各运行五次。旧连接退出的测试有一次在原实现返回监督失败，候选早期运行也观察到相同差异。最终所选测试全量通过。真实 Agent、原生窗口验收、性能测量和 macOS 13 实机验证未执行。 [工程验证入口](../../Verification/README.md)
