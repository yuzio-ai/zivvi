# Zivvi 项目 Agent 规范

适用于仓库内的开发、审查、整改和验收。使用与运行要求见 [README](README.md)。

## 工程入口与代码位置

- 使用 [Zivvi.xcodeproj](Zivvi.xcodeproj) 的共享 `Zivvi` scheme 构建主应用和运行两组单元测试。新增源码、资源或测试时，确认目标 target 已包含该文件。
- [Packages/SwiftACP](Packages/SwiftACP/) 提供独立的 `ACP` 库和 `ACPTests`。协议和帧传输在包内，应用策略、权限和监督回执在宿主模块。包内使用 SwiftPM 独立验证，再按影响面验证 Xcode 消费方。
- `Features/` 的项目模块依赖限于 `AgentRuntimeCore` 和 `OrchestrationCore`，不得直接引用 `ACPRuntimeAdapter` 或 ACP 原始协议类型、解析后端会话文件或持有 SwiftData 模型。
- 本地化目录 `Localizable.xcstrings` 分布在 `Zivvi`、`OrchestrationCore`、`ACPRuntimeAdapter` 和 `AgentRuntimeCore`，新增或删改用户可见文案时同步维护所属 target 的词条并清理过期键。变更第三方图标或服务商标识时同步更新 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。

## 正式发布前的兼容性

开发版本以当前数据契约为准。可替换本地 Schema 和内部接口，清理被替代的实现与夹具，无需为旧开发数据编写迁移。重置前列明具体路径和数据影响，经确认后仅处理指定的 Zivvi 数据。外部协议兼容、用户数据所有权和故障恢复要求持续适用。正式发布时按发布策略另行制定迁移规则。

## 按任务加载项目知识

- 涉及产品定位、人机协作、工作数据归属或跨 Agent 接续时，查阅[产品规范](PRODUCT.md)。
- 桌面界面设计、实现或审查按 [UI/UX 设计](DESIGN.md)、[设计令牌](DESIGN_TOKEN.md)及相关已批准规格执行，复用 [DesignSystem](Zivvi/DesignSystem/)。读取[极简桌面界面审查 Skill](.agents/skills/minimal-desktop-ui-review/SKILL.md)，交付前按 Skill 自查界面改动，说明待运行验证项。
- ACP、会话与进程生命周期、持久化及模块边界见[软件架构](ARCHITECTURE.md)及其专项链接。审批、流式对话或接力等跨层任务同时查阅相关 UI 规格。
- 验证与产物处理见[工程验证](Verification/README.md)。普通逻辑或文档任务按改动查阅相关实现、测试和文档。按需读取历史基线和报告。

## 独立代码审查

- 改变功能行为、接口契约或带来实质回归风险的代码变更，默认运行 `review-loop` Skill，由 `deep_review` 子智能体独立审查，主智能体核实发现、修复、验证并安排复审。简单文案、纯格式调整和低风险机械性修改可跳过。
- 用户明确要求只审查时，仅交付独立审查报告。
- 独立审查结论由 `deep_review` 给出。Skill 未加载时，可按同一流程直接调用该角色。无法完成独立审查时，报告具体阻碍和待完成项。
- 工程交付以最终候选版本为准。必要的工程验证通过，且适用的独立审查获得 `PASS` 后，才可声明工程交付完成。

## 构建与验证

- 默认只做工程交付。完成代码修改，按改动需要执行工程验证，并说明改动范围、验证结果和已知风险。工程验证包括编译、运行 [单元测试](Tests/) 和集成测试、验证构建产物，以及运行 [隔离验证脚本](Scripts/run-isolated-verify.sh)。
- 原生 macOS 验收须经用户在当前任务中明确授权，并按授权范围执行。适用范围包括启动应用核对窗口、滚动、交互或辅助功能，以及采集原生运行性能证据。测试或验证脚本涉及上述原生验收时，其中的原生验收步骤同样须经授权。
- 命令行默认用隔离脚本，按影响面选择[验证工具](Verification/README.md)。原生结论须有运行证据，性能结论对应实际构建、场景与数据规模。
- 优先用合成夹具或无推理用例验证。真实 ACP 推理用例会使用本机认证并产生模型调用费用，按 [ACP 探针说明](Verification/README.md#acp-兼容性探针)确认授权。诊断 App 使用独立 Bundle Identifier 与隔离数据目录。证据和诊断配置中不要写入凭据或钥匙串环境变量的值。
- 交付前核对并清理本任务的验证产物，先导出必要证据。共享 `build/` 在本任务最后一次构建或测试后清理，清理前确认其他任务没有使用它。保留产物须说明路径、原因与清理条件。按[证据与清理流程](Verification/README.md#证据与清理)处理结果包、重跑和临时 App。
