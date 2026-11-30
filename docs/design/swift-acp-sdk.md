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
| 中 | v1 标量兼容、遗留模型字段及安全约束超出通用 wire 类型。 | 保留 wire 兼容和错误归类。运行时模型投影、显示占位、图片预算、HTTPS 规则、目录访问与审批留在 Adapter。 |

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
| `session/new`、`session/prompt`、`session/update` | 基础会话与轮次。stdio 双向传输，逐条 LF 分帧，stderr 独立。 | SDK 提交 Prompt 后交付请求句柄，结果独立等待。Zivvi 处理更新、内容、工具投影与送达证据。SDK wire 值保留未建模字段。 | SDK 双会话交错、真 Pipe、合成流式轮次 |
| `session/cancel`、`$/cancel_request` | 前者取消会话当前轮并由原 Prompt 返回终态。后者按请求 ID 取消一个请求。 | SDK 分开会话通知及请求取消。宿主取消审批、等待原轮次结算并处理结果未知。 | SDK 请求取消和迟到响应，Zivvi 停止、审批取消、退役 |
| `authenticate`、`logout`、终端认证 | 认证按握手通告选择。注销与终端认证有各自能力。 | SDK 建模和编码，Zivvi 负责交互、终端授权、退出确认和换连接。 | Zivvi 认证与替换，合成 Agent 登录和注销 |
| `session/load`、`session/resume` | Load 按 `loadSession` 开启并在回复前回放。Resume 依赖会话能力并直接恢复。 | SDK 按能力构造调用，Zivvi 分离回放与实时输出，并在派发锁内处理响应前的更新。 | Zivvi 回放、历史、会话接力和恢复 |
| `session/list`、`session/delete`、`session/close` | 按各自的会话能力开放。Close 只释放指定会话。不存在的会话允许按 `-32002` 收敛。 | SDK 调用与路由复用同一连接。Zivvi 核对目录、分页、关闭回执、终端清理，缺少 Close 能力时保留独立路径。 | SDK A/B 隔离，Zivvi 共享连接和独立回退，合成历史与删除 |
| 配置、模式与模型 | `session/set_config_option` 支持默认的 Select。Boolean 需要额外能力。`session/set_mode` 属于 v1 模式接口。 | 支持 Select 和空列表更新。保留 `models` / `session/set_model` 兼容及既有降级路径。当前宿主未通告 Boolean。 | Zivvi 配置、排序、回包和 Legacy 回归 |
| `session/request_permission`、`elicitation/*`、`fs/*`、`terminal/*` | 权限是基础客户端请求。文件、终端及 Elicitation 模式按能力开放。 | SDK 负责 wire 分类、请求范围与默认拒绝。Zivvi 负责实时授权、工具目标变化、Elicitation 的 HTTPS 与表单校验、目录文件身份及受监督终端。 | SDK 默认拒绝和精确 ID，Zivvi 权限回归及合成权限、文件、终端、Elicitation |
| 扩展和未覆盖的可选能力 | v1 支持新增能力及扩展字段。 | `ACPCall` 提供原始调用。当前覆盖范围以 Zivvi 消费为准，Subagents、额外工作目录、新的取消能力及 v2 需各自设计和验证。 | 能力默认关闭，已支持调用与未知字段解析 |

[ACP v1 方法与能力](https://agentclientprotocol.com/protocol/v1/overview) · [v1 Schema](https://agentclientprotocol.com/protocol/v1/schema) · [会话建立与关闭](https://agentclientprotocol.com/protocol/v1/session-setup) · [认证](https://agentclientprotocol.com/protocol/v1/authentication) · [提示轮次](https://agentclientprotocol.com/protocol/v1/prompt-turn) · [请求取消](https://agentclientprotocol.com/protocol/v1/cancellation) · [配置选项](https://agentclientprotocol.com/protocol/v1/session-config-options) · [stdio](https://agentclientprotocol.com/protocol/v1/transports)

## 兼容差异及风险

- JSON-RPC 2.0 要求 `jsonrpc: "2.0"`，成功与错误响应互斥。现有解析器允许省略版本、对混合响应优先读错误，面向单 JSON 对象 ACP 帧。它接受可精确表示为整数的数值 ID，拒绝布尔、非整数及超出本机有符号整数的值。严格化、批处理或新增协议版本会影响现有互通范围。 [JSON-RPC 2.0](https://www.jsonrpc.org/specification)
- 对于配置修改后缺少完整配置列表的响应，Zivvi 仍以原接收序号核对更新，并保留既有兼容行为。规范要求 Agent 返回完整选项。 [ACP v1 配置响应](https://agentclientprotocol.com/protocol/v1/session-config-options)
- 早到缓存、待处理请求、入站队列和帧皆有限额。会话 ID 使用记录会随同一常驻连接使用过的唯一 ID 增长，用于阻止错误复用。重绑依靠派发锁、关闭响应和已排空的消息建立边界。若 Agent 在确认关闭后继续发送旧会话消息，v1 更新没有独立的绑定代际可用于识别。
- SwiftPM 路径依赖使用相同 checkout。Xcode 在多处消费者间共享库产物，第三方依赖继续沿用工程锁定。独立发布和最低部署系统的实机验证属于各自的交付范围。 [Apple 本地包集成](https://developer.apple.com/documentation/xcode/editing-a-package-dependency-as-a-local-package) · [Swift PackageDescription](https://docs.swift.org/package-manager/PackageDescription/PackageDescription.html)

## 实施核对

- 将 JSON-RPC ID、消息分类、待请求、回包顺序、取消及有界队列迁入包。从 stdio 提取的写入与 LF 分帧由受监督进程和独立消费者复用。保留旧 RPC 的调用入口供配额、标题与监督使用。
- App 发送保持同步准入和分离等待。SDK 的异步入口在现有待请求限额内调度写入，并在首字节前核对取消。连接终止释放待处理名额，已接收的响应仍可领取。每个请求只登记一个响应等待者。取消和超时按等待令牌核对，写入失败回传给预先登记的回调。显式请求 ID 在同一连接内只使用一次，避免迟到响应结算后续请求。
- 提取 SDK 会话路由及客户端请求格式。建会话尝试结束、重新开始或分离对应端点时清除早到更新。Host 继续以同一派发锁协调会话生命周期、历史、端点和清理。
- Wire 对象从不可变 JSON 快照生成。Zivvi 专属模型投影、诊断提示和敏感操作留在宿主。SDK 默认拒绝未配置的客户端操作。

## 验收结果

SDK 的独立构建、14 个用例和外部 SwiftPM 消费者已通过。最终候选在 macOS 27.2.1 / Xcode 27.2 通过 120 项 Zivvi 工程测试和 12 项合成 ACP 探针，FakeRuntime 连接和清理通过。Debug 和 Release 应用包均已核对实际嵌入的 ACP.framework、动态依赖及签名。覆盖范围包含消息关联、队列背压、首字节取消、共享会话、独立回退、本地授权、认证、历史、接力和监督回执。

对照 `1a45f2d` 的两项认证清理用例各运行五次。旧连接退出的测试有一次在原实现返回监督失败，候选早期运行也观察到相同差异。最终所选测试全量通过。真实 Agent、原生窗口验收、性能测量和 macOS 13 实机验证未执行。 [工程验证入口](../../Verification/README.md)
