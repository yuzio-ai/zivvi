# 任务工作区验收矩阵

本表区分确定性工程证据与需要独立授权的产品实测。PASS 指表内指明的观察；FAIL 指已观察到不符合契约；INCONCLUSIVE 指已有证据不足以定论；未验证指没有执行该项。本次只执行工程验收。历史候选为 Phase 1 `f010647671`、Phase 2 `5079315b74`、Phase 3 `6d8265afc5`、Phase 4 `302911bda1`、Phase 5 `195ffc982c`。相应报告和逐项用例保留在本地 `.verification-runs/phase*`；版本控制内的测试及契约可复核、重跑。各阶段回归有重叠，不把历史测试计数相加。

| 项 | 工程判定与证据 | 超出该证据的验收 |
| --- | --- | --- |
| TW-01 | PASS。CanonicalHistoryStoreTests、SessionHandoffTests 从本地读取根/子流、离线归档并保留来源。 | 外部未暴露历史没有可读性承诺。 |
| TW-02 | PASS。SessionHistoryCaptureTests 与 CanonicalHistoryStoreTests 验证新格式的稳定段、重连、回放、重复工具 ID 和部分覆盖。 | 按确认的开发策略验收新格式。 |
| TW-03 | PASS。真实库失败回滚、孤立附件回收、历史删除与晚到事件；Phase 1 故障证据。 | 限已提交检查点。 |
| TW-04 | PASS。TaskWorkspaceTests、ContinuityAcceptanceTests 验证零任务/阶段及会话多重关联。 | — |
| TW-05 | PASS。TaskWorkspaceTests 与 TaskMCPTests 验证重复请求、操作不匹配、同名任务与丢失响应。 | — |
| TW-06 | PASS。两个存储实例、不同 Agent 向同一 revision 提交，冲突可见，读新版本后合法修改仍在。TaskWorkspaceTests。 | — |
| TW-07 | PASS。TaskWorkspaceTests 验证撤权、越权、错误范围、非法转换与过期版本；SwiftData 失败不发布新状态。 | — |
| TW-08 | PASS。TaskWorkspaceTests 的轮次观测、暂停补录和验收失败，零阶段任务显式完成。 | — |
| TW-09 | PASS。并行、重排、移出计划、来源变化引发失效和重新打开，保留原有完成历史。TaskWorkspaceTests。 | — |
| TW-10 | PASS。TaskWorkbenchIntegrationTests、GuidanceJournalTests 用真实工具及存储核对 Dashboard，覆盖 Agent 自述与未知结果。 | — |
| TW-11 | PASS（合成 ACP）。生产宿主装配收到实际 MCP 请求，持久化回执驱动双视图；无 MCP 可降级。 | 真实 Agent 是否按自然语言采用工具未验证。 |
| TW-12 | PASS。TaskWorkbenchIntegrationTests、WorkbenchTests 验证类型化标签、草稿、后台运行与编辑器。 | 原生窗口交互未验证。 |
| TW-13 | PASS。WorkHistoryNavigationTests 验证精确消息、分页与导航 revision；TaskDashboardTests 验证阅读位置。 | 原生滚动和焦点未验证。 |
| TW-14 | PASS。多级子流、直接上级、未知父、循环与只读历史，见导航及 Handoff 测试。 | 真实 Agent 暴露的子会话能力需独立取证。 |
| TW-15 | PASS。多关联选择与运行授权独立；项目删除、归档、卸载后的本地引用有回归。 | — |
| TW-16 | PASS（合成 ACP）。实际代理端口、Skill 读取、已保存方案锚点和单次创建许可；关闭抑制与来源失效见 SemanticGuidanceTests。 | 真实 Agent 自发提出建议未验证。 |
| TW-17 | PASS。无调用、未知、封口、读空与迟到确认由 SemanticGuidanceTests、GuidanceJournalTests 验证。 | — |
| TW-18 | PASS（组件）。GuidancePresentationTests 核对提示优先级与四张离屏图。 | 实际窗口共存与 VoiceOver 未验证。 |
| TW-19 | PASS（工程）。ContinuityAcceptanceTests、TaskWorkspaceTests、SessionHistoryCaptureTests。真实存储中的小任务、并行阶段、每阶段主要会话、同一主会话和四个独立子流共享同一状态规则。 | 子流使用合成观测，未运行真实模型编排。 |
| TW-20 | PASS（工程）。WorkContinuityTests、WorkContinuationTests、TaskWorkbenchIntegrationTests。验证恢复投影、精确引用、两个 Runtime 身份、独立授予 WorkAccess、重启与陈旧确认。 | 两个真实 Agent 的互操作未验证。 |
| TW-21 | INCONCLUSIVE（全项）。组件、离屏、设计系统有工程证据。 | 完整项未验证。需要真实窗口、键盘、焦点、VoiceOver 记录。 |
| TW-22 | PASS（工程）。TaskWorkbenchIntegrationTests、WorkHistoryNavigationTests、WorkContinuityTests、SessionHandoffTests。无 MCP 配置、无子流、已保存部分历史及卸载分别核对，准确区分可读范围。 | 真实第三方适配覆盖未验证。 |

[自主历史](../design/session-work-history.md) · [任务领域](../design/task-management.md) · [工具与 Dashboard](../design/task-workspace-integration.md) · [双向导航](../design/work-history-navigation.md) · [主动引导](../design/proactive-guidance.md) · [接续契约](../design/task-work-continuity.md)

## 真实 Agent 与原生复验步骤

本轮只读取了本机可执行文件的版本。Antigravity CLI `agy --version` 返回 1.5.18，安装的桌面应用 2.36.0。下表的真实 Agent 列仍需针对具体候选重新核对版本。合成 ACP 结果不证明真实 Agent 具有同样行为。

| 可观察能力 | 真实 Antigravity |
| --- | --- |
| 工作会话 ACP 握手、实际协商的版本与 capabilities | 未验证 |
| MCP 配置被接收、tools/list 返回预期工具 | 未验证 |
| 产品 Skill 实际加载；Agent 按 Skill 使用工具 | 未验证 |
| 讨论中提出结构化建议；读取精确方案后创建任务 | 未验证 |
| 自然语言开始、更新、暂停、恢复、完成任务并返回领域回执 | 未验证 |
| 实际提交后双视图一致、精确导航、重启后任务/历史仍在 | 未验证 |
| 第二个真实 Agent 使用独立权限接续同一阶段 | 未验证 |

1. 单独取得推理或原生交互授权后，在固定提交或“基线 + 候选补丁”建干净副本。使用共享 Zivvi scheme、专用 Bundle ID 和独立 DerivedData，启动该诊断应用时传入 `--state-dir <新的临时目录>`。隔离工作区初始为空，正式数据不会迁入；退出诊断应用、重新打开常用应用即可返回原工作区。记录 macOS、设备、Xcode、构建配置、CLI 版本及选用的 Agent。本轮未执行该切换。
2. 新建脱敏 Git 项目、可识别的分支和一个独立 worktree。通过应用设置配置实际 `agy acp`。在普通会话讨论“如何验证已保存工具输出的恢复”，请 Agent 先讨论方案。记录协商能力、工具发现、Skill 实际读取和结构化提议各自的证据。仅有自然语言回复时在对应环节记录未采用，不手工伪造工具调用。先关闭一条建议，再用实质不同的方案等待下一条。
3. 在 Composer 写入待保留草稿并附合成文件，确认方案来源再点击创建。核对只提交该方案、草稿附件仍在、创建回执的 operationID/目标/revision 与 Dashboard 一致。通过任务页为实际会话显式授权目标，请 Agent 按自然语言开始、记录决定、暂停、恢复、完成；每次比较真实回执、双视图、阶段轨道。无工具/权限时记录降级分支。保存脱敏操作次序、版本与结果，不输出票据或密钥。
4. 用同一任务分别验证新会话与原会话换 Agent。审阅目录、候选、允许资料与来源，准备后应无推理或任务变更。换段后单独授权，实际发送一次再读当前 revision。用另一窗口改计划并在确认后更新验收，验证原确认需要重审。对未知送达先核对原操作。仅有一个真实 Agent 时，将跨真实 Agent 一项保留为未验证。退出、重开同一隔离目录，再检查任务、原段历史与精确消息。
5. 原生界面逐项记录浅色/深色、最窄支持宽度、长标题和不同字号。打开任务标签两次，验证单实例，切换双视图及执行轨道。准备零阶段、并行阶段、已失效证据、丢失历史的独立夹具；从任务进根/子/精确消息，逐级返回。记录草稿、附件、阅读位置和后台执行是否保留。让审批、认证、错误、任务关系与普通建议覆盖各自状态，检查关闭、等待、失败、恢复及同屏优先级。
6. 用键盘逐个操作创建、关闭、查看来源、阶段选择和接力，记录 Tab/Shift-Tab、Space、Esc、焦点恢复。开启 VoiceOver，逐场记下实际朗读内容和顺序；检查禁用态、未知、截断、错误、操作目标及结果。每项保存对应候选、场景、窗口尺寸、观察和图片或可读运行记录。
7. 原生性能授权后，以同一 Release 构建及固定夹具重复三次冷启动与滚动。建议 4 个项目、512 个任务、每流 1,000/10,000 条 1 KiB 消息、4 个并行流。记录进程峰值驻留内存、帧间隔分布、主线程长停顿和采样窗口；明确是否包含首次布局及导入。用 Instruments 的实际可用模板采样。工程测试的数据库与投影毫秒数仅作为对照。导出脱敏证据，退出诊断 App 后注销并清理临时应用与数据。

### 单独授权后的原生启动入口

在已核对指纹的候选副本根目录执行。此段是后续人工步骤。本轮没有运行。

```sh
trial="$(mktemp -d "${TMPDIR:-/tmp}/zivvi-continuity-native.XXXXXX")"
mkdir "$trial/state"
xcodebuild -project Zivvi.xcodeproj -scheme Zivvi -configuration Release \
  -destination 'platform=macOS' -derivedDataPath "$trial/dd" \
  ZIVVI_BUNDLE_IDENTIFIER=ai.yuzio.zivvi.continuity-acceptance build
app="$trial/dd/Build/Products/Release/Zivvi.app"
open -n "$app" --args --state-dir "$trial/state"
```

重启复验时退出该诊断 App，再使用同一条 `open` 命令，保留相同的 `trial` 与数据目录。测量帧率、内存和 VoiceOver 时记录对应的窗口、操作顺序和持续时间。验收结束后先导出脱敏证据，再按[临时 App 清理流程](../../Verification/README.md#证据与清理)注销诊断 App 并清理本次 `trial`；正式数据路径不参与这些步骤。
