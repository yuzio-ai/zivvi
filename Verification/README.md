# Zivvi 工程验证

在仓库根目录运行以下命令。默认使用临时目录，结束后自动清理。

```sh
Scripts/run-isolated-verify.sh --tool runtime-verify
Scripts/run-isolated-verify.sh --tool runtime-verify -- --baseline
Scripts/run-isolated-verify.sh --tool acp-compat-probe -- --suite fake
```

`runtime-verify` 通过 FakeRuntime 验证连接和清理。`--baseline` 测量领域事件投影耗时。

## 设计系统审查

修改生产 UI 时可从仓库根目录运行报告型扫描，并结合[组件索引](../docs/design/design-system-components.md)和[界面审查 Skill](../.agents/skills/minimal-desktop-ui-review/SKILL.md)核对候选。

```sh
python3 Scripts/audit-design-system.py
python3 Scripts/audit-design-system.py --baseline HEAD~1 Zivvi/Features/Settings Zivvi/App/ZivviApp.swift
python3 Verification/Fixtures/check-design-system-audit.py
```

脚本扫描 `Zivvi/` 中的生产 Swift 源码，跳过常见生成源码文件名以及测试目录。规则覆盖直接 RGB／灰度颜色字面量、直接固定字号和系统图标构造调用。TSV 区分当前候选在基线中已存在还是新增，优先匹配忽略空白和注释后相同的行，其余按同一文件内的规则及调用内容匹配。相邻且无上下文差异的重复调用按同签名计数。换文件、调整调用结构或重命名可能报告为新增。结果定位到行，标注人工核对理由及已知的集中回退或主题定义。

扫描使用轻量词法识别注释、文本及带 `#` 分隔符的 Swift 正则，包括转义的终止符。字符串插值、裸正则、间接调用、别名、复杂 Swift 表达式和外部资产仍需人工核对。人工复核包括局部几何、命中区、原生控件和专项样式。命中只产生报告，运行失败使用非零退出码。视觉及交互按[现行验收要求](../DESIGN.md#视觉与交互验收)取证。

修改扫描规则时，运行上述夹具复验词法屏蔽、数字字面量、路径筛选、基线归属及退出码。固定颜色和字号支持带分隔符的数字、科学记数和 Swift 进制字面量。夹具使用临时 Git 仓库和合成 Swift 源码。 [审查脚本夹具](Fixtures/check-design-system-audit.py)

## 单元测试

按测试方法选择纯逻辑用例，例如目录分页和额度投影。可重复传入 `--only-testing`。

```sh
Scripts/run-isolated-verify.sh --scheme Zivvi --action test \
  --only-testing ZivviTests/ProjectFilesTests/testProjectNavigatorPaginatesWithinTheExpandedDirectory \
  --only-testing ZivviTests/Workbench20Tests/testQuotaMetricDistinguishesUnknownZeroSmallAndExpiredWindows
```

全量命令为 `Scripts/run-isolated-verify.sh --scheme Zivvi --action test`，会执行打开原生窗口的用例。按[项目规范](../AGENTS.md#构建与验证)取得原生验收授权后再运行这些用例。只编译测试使用 `--action build-for-testing`。

XCTest 进程通过 `QuotaCLIProcessPolicy` 跳过 Codex 和 Antigravity 额度探测。其他诊断可使用 `--fake` 或 `ZIVVI_DISABLE_QUOTA_PROBES=1`。

### 自主会话历史

`CanonicalHistoryStoreTests` 验证持久化、故障、分页、删除和回收；`SessionHistoryCaptureTests` 验证根与子会话采集、流式检查点及回放来源。`SessionHandoffTests` 通过实际工作台入口覆盖 Agent 移除后的离线读取、接力和草稿送达。按上节隔离测试命令追加相应的 `--only-testing ZivviTests/<测试类名>`。数据和稳定引用语义见[自主工作历史](../docs/design/session-work-history.md)。

## SwiftACP 独立验证

独立包的测试只导入公开的 `ACP` API。真实 Pipe、受监督进程、共享连接退役、授权和历史恢复由 Xcode 宿主测试覆盖。

涉及 SwiftACP 的 PR 和推送到 `main` 时，GitHub Actions 运行包的严格格式检查。 [格式工作流](../.github/workflows/swiftacp-format.yml) · [本地格式化命令](../Packages/SwiftACP/README.md#code-formatting)

```sh
Scripts/run-isolated-verify.sh -- swift build --package-path Packages/SwiftACP
Scripts/run-isolated-verify.sh -- swift test --package-path Packages/SwiftACP
Scripts/run-isolated-verify.sh --scheme Zivvi --action test \
  --only-testing ProcessSupervisionTests \
  --only-testing ZivviTests/ACPRuntimeTests \
  --only-testing ZivviTests/ACPWorkspaceTests \
  --only-testing ZivviTests/AgentBindingTests \
  --only-testing ZivviTests/ACPSessionTitleTests \
  --only-testing ZivviTests/SessionHandoffTests
```

在外层沙箱拒绝启动 SwiftPM 的嵌套 Manifest 沙箱时，独立零依赖包可以在已隔离工作区内给 `swift build` 或 `swift test` 增加 `--disable-sandbox`。 [包入口](../Packages/SwiftACP/README.md)

ACP v1 可选能力通过注入传输和合成 Agent 验证。`ACPRuntimeTests/testOptionalCapabilitiesThroughSharedSessionAndDedicatedResume` 覆盖完整恢复参数重发、Boolean 更新、计划替换、压缩回放、实时通知、嵌套子会话、反向请求授权和取消。夹具只记录参数是否匹配，不记录系统提示词正文。

## ACP 兼容性探针

独立验证 ACP v1（`protocolVersion: 1`）客户端传输、握手、模型/模式探测、权限交互、取消中断、会话恢复（`session/load`）及 `zivvi-supervisor` 进程树监督清理。支持无外部依赖的合成夹具 `Verification/Fixtures/fake-acp.py` 以及真实 ACP v1 Agent（默认自动探测 Antigravity CLI `agy acp`）。

```sh
Scripts/run-isolated-verify.sh --tool acp-compat-probe -- --suite fake
Scripts/run-isolated-verify.sh --tool acp-compat-probe -- --suite local --command /opt/homebrew/bin/agy --arg acp
Scripts/run-isolated-verify.sh --tool acp-compat-probe -- --suite real --command /opt/homebrew/bin/agy --arg acp --proxy http://127.0.0.1:7897
```

可选参数：`--suite <fake|local|real>`、`--command <可执行文件路径>`、`--arg <参数>`（可重复传入）、`--cwd <目录>`、`--proxy <代理地址>`、`--allow-permissions`（仅 `real` 用例允许自动放行权限请求）、`--prompt <自定义提示词>`、`--output <输出目录>`、`--unsupervised`（仅供研究原始行为）。

| Suite | 内容 | 模型调用 |
|---|---|---|
| `fake` | 基于 `Verification/Fixtures/fake-acp.py` 回归握手、版本不兼容、流式回合、工具与 Diff 映射、权限审批/取消、取消中断、`session/load` 回放与监督清理 | 无 |
| `local` | 针对本机真实 ACP v1 Agent（默认 `agy acp`）执行无推理 `initialize` / `session/new` / 能力与模式/模型字段探测及监督退出清洁度检查 | 无 |
| `real` | 显式授权后的真实模型对话、工具执行、权限交互、取消与恢复验证 | 有 |

探针报告默认写入 `.verification-runs/acp-compat-probe/<runID>/`。指定 `--output` 时使用新目录或空目录。每个 `--arg` 的下一项原样传给 Agent。报告保留用例、结果、耗时、失败类别及可用的数值协议错误码。能力、会话元数据和命令参数只记计数或状态。日志记录用例结果及失败类别。原始错误、Agent 进程输出和夹具回执留在验证执行过程。

通过隔离脚本的 `--tool` 和 `--evidence-dir` 自动导出 JSON 时，使用探针的默认输出位置。

## 隔离验证操作

本节适用于工程验证和已获授权的原生验收，执行边界见[项目规范](../AGENTS.md#构建与验证)。

[隔离脚本](../Scripts/run-isolated-verify.sh)默认使用当前工作区快照，将源码、DerivedData、结果包和夹具收拢在单一临时目录。用 `--archive` 或 `--source-dir` 指定其他源码，按需传入 `--patch` 和 `--overlay`。正常退出时默认清理。收到 `SIGINT` 或 `SIGTERM` 时先终止当前验证进程组，再清理。

编译和测试用 `--scheme` / `--action`。首个失败即停止并返回该次 `xcodebuild` 的退出码。集成验证使用 `--tool`，工具参数放在 `--` 之后。用 `-- <command...>` 运行自定义命令，构建使用 `ZIVVI_DERIVED_DATA`。脚本保留自定义命令的失败退出码。验证命令成功后，证据导出或清理失败仍会使脚本以非零状态退出。完整参数见脚本的 `--help`。

需要增量构建或保留本地调试 App 时，复用仓库根目录下的 `build/`，传入 `-derivedDataPath build`。`build/` 和 `.verification-runs/` 均已被 Git 忽略。

按[项目规范](../AGENTS.md#构建与验证)为诊断 App 使用独立 Bundle Identifier 与隔离目录。通过启动参数 `--state-dir <dir>` 或内嵌 `DiagnosticsConfiguration.json` 的 `--state-dir` 键指定临时工作台目录。启动参数优先。 [配置读取](../Zivvi/App/AppSettings.swift)

## 证据与清理

- 用 `--evidence-dir` 指定本次运行的新目录。脚本在证据完整复制后发布目录。只保留交付、复核或排查所需的摘要、必要日志片段和截图。交接证据放入对应的 `.yuzio/cohestra/handoffs/<task>/`，其他本地证据可放入 `.verification-runs/`。正式文档与交付物引用导出后的路径。
- 内置和自定义结果包均需显式传入 `--save-xcresult`，通过 Xcode 的引用对象检查后才导出。取消时跳过结果包。重跑后及时清理被替代且没有证据引用的结果包、日志和夹具。
- 导出必要证据后，删除本任务的临时构建目录、导出的 `.app` 和无需保留的运行输出。共享 `build/` 的清理时机与并行保护按[项目规范](../AGENTS.md#构建与验证)执行。验证过程中启动过临时路径或非标准目录里的 `Zivvi.app` 时，删除前须从 LaunchServices 注销（`lsregister -u <app-path>`），也可在删除后清理失效注册，避免系统「打开」和 Spotlight 保留重复图标。
- 因阻塞确需保留现场时才使用 `--keep-on-failure`，交付时注明保留路径、原因和清理条件。

### 手动隔离

无法使用包装脚本时，按以下方式手动隔离。

1. 用 `mktemp -d "${TMPDIR:-/tmp}/zivvi-<task>-XXXXXX"` 创建单一根目录并保存到 `SANDBOX_DIR`。将临时源码、DerivedData、App、夹具、日志和测试结果放在该目录内。
2. 用 `trap 'rm -rf "$SANDBOX_DIR"' EXIT` 绑定退出清理。退出前按本节规则导出证据。
3. 交付前确认临时目录及其中的 `Zivvi.app` 已删除。若启动过临时 App，按本节规则处理 LaunchServices 注册。

### 可信任务领域

`Scripts/run-isolated-verify.sh --scheme Zivvi --action test --only-testing ZivviTests/TaskWorkspaceTests` 覆盖 TW-04～09 和 TW-10 的已提交投影。按影响面同时选择 CanonicalHistoryStoreTests、SessionHistoryCaptureTests、SessionHandoffTests、WorkspaceTests 和 TurnNotificationTests。夹具位于 [WorkTaskFixtures](../Modules/OrchestrationCore/TaskWorkspace/WorkTaskFixtures.swift)，实现与适配器边界见[领域契约](../docs/design/task-management.md)。

进程中断探针在同一个隔离目录内使用 Debug 框架和全新的数据库。分别在 SwiftData save 前、save 成功后以指定退出码直接退出进程，然后由另一个进程验证未提交操作查空、已提交操作可重放及任务只有一条变更。运行入口如下。

```sh
Scripts/run-isolated-verify.sh -- bash -ec '
  xcodebuild -project Zivvi.xcodeproj -scheme Zivvi -configuration Debug \
    -derivedDataPath "$ZIVVI_DERIVED_DATA" build-for-testing
  Scripts/verify-task-transaction-crash.sh
'
```

### 工作连续性与最终验收

以下两个分组只使用工程夹具和隔离数据。可选环境变量 `ZIVVI_SWIFTPM_CACHE` 指向本机已有的 Xcode SourcePackages，脚本会复制到本次独立 DerivedData。证据目录须使用新路径。

```sh
Scripts/run-isolated-verify.sh --label continuity-workbench --evidence-dir /tmp/zivvi-continuity-workbench -- Scripts/verify-task-continuity.sh workbench
Scripts/run-isolated-verify.sh --label continuity-runtime --evidence-dir /tmp/zivvi-continuity-runtime -- Scripts/verify-task-continuity.sh runtime
```

工作台分组导出 xcresult 摘要和离屏附件，日志包含 `ZIVVI_CONTINUITY_SCALE` 和 `ZIVVI_HISTORY_SCALE` 的负载测量。Runtime 分组覆盖 ACP、接力与会话控制。真实推理、窗口交互、VoiceOver 和原生性能使用独立授权和记录。[完整验收矩阵与实测步骤](../docs/reports/task-workspace-acceptance.md)
