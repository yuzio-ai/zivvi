# Zivvi 组件索引

共享组件负责展示、布局和通用交互。调用方提供业务状态、文案、绑定和事件回调，并处理副作用。复用前对照页面规格和[令牌实现入口](../../DESIGN_TOKEN.md#实现入口)。组件随 Zivvi App target 编译，依赖 App 资源的图标使用主 Bundle。嵌入独立合成场景时，可用 `.zivviTypography(...)` 注入字号档位。

| 组件与源码 | 关键参数和状态 | 适用范围与典型调用 |
| --- | --- | --- |
| [FlatControlButtonStyle](../../Zivvi/DesignSystem/FlatControlButtonStyle.swift) · [IconButtonLabel](../../Zivvi/DesignSystem/SymbolIcons.swift) | 处理常态、按下、打开、选中、悬停、禁用及调用方传入的键盘焦点。图标标签提供固定 26 pt 操作框。 | 工作台工具栏、确认操作、Composer 菜单触发器。调用方为纯图标按钮提供可访问名称。发送／停止沿用各自的状态与几何。 |
| [FlatDisclosureStyle / FlatDisclosureChevron](../../Zivvi/DesignSystem/FlatDisclosureStyle.swift) | 展开绑定、箭头位置、可选悬停和按下底色。默认整行操作并朗读展开状态。 | 设置分组与审批详情。工具时间线的摘要、运行态动效及折叠规则由 Transcript 维护。 |
| [FlatMenu / FlatMenuItems / FlatMenuPanel / FlatMenuRow](../../Zivvi/DesignSystem/FlatMenu.swift) | `FlatMenu` 提供原生 popover、可选打开绑定与焦点恢复。通过其 `select` 回调选择时，菜单先关闭，再执行动作。`FlatMenuItems` 管理键盘导航、选中与禁用项，并调用条目的动作。`FlatMenuPanel` 与 `FlatMenuRow` 提供面板和行的呈现。 | 设置 Picker、工具栏菜单，也可在新会话项目选择或会话导入列表单独复用 `FlatMenuRow`。页面负责列表焦点、关闭与执行时机。 |
| [AnchoredCardStyle](../../Zivvi/DesignSystem/AnchoredCardStyle.swift) | 共用原生浮层与鼠标悬停预览的视觉默认值。悬停预览忽略命中和辅助功能。 | 用于会话卡片预览和功能浮层。系统菜单沿用系统控件。 |
| [FlatSegmentedControl](../../Zivvi/DesignSystem/FlatSegmentedControl.swift) · [FlatToggleStyle](../../Zivvi/DesignSystem/FlatToggleStyle.swift) | 分段使用选项、标题和选择绑定。Toggle 使用开关绑定及 `compact`，通过原生开关语义提供辅助功能。 | 智能体设置标签及模型筛选、设置开关。离散面板选项可用 Settings Picker。 |
| [FlatConfirmation](../../Zivvi/DesignSystem/FlatConfirmation.swift) · [ConfirmationPanel](../../Zivvi/DesignSystem/ConfirmationPanel.swift) | 确认请求提供标题、正文和操作，调用方处理确认与取消。 | 退出和工作台确认。工具授权的风险、快捷键与执行语义沿用 Composer 专项规格。 |
| [FlatEmptyState](../../Zivvi/DesignSystem/FlatEmptyState.swift) · [FeedbackBanner](../../Zivvi/DesignSystem/FeedbackBanner.swift) | 空态提供标题、说明、功能图标和可选操作。Banner 提供文本及警告／信息标记。 | 编辑区无内容／读取失败、启动失败、设置错误与工作台通知。新会话品牌欢迎页使用自己的品牌呈现。 |
| [FlatProgressView](../../Zivvi/DesignSystem/FlatProgressView.swift) · [InfinityLoadingIcon](../../Zivvi/DesignSystem/InfinityLoadingIcon.swift) | 前者为不定进度，支持标题、系统控件大小及减少动态效果。后者用于品牌加载表达。 | Git Diff、文件读取和设置检查。确定进度使用有进度值的控件。 |
| [HoverFeedback / ResizeDividerStyle](../../Zivvi/DesignSystem/HoverFeedback.swift) · [WorkbenchScroller](../../Zivvi/DesignSystem/WorkbenchScroller.swift) | 有专用底色的控件使用叠色反馈。拖拽边界共用热区、线宽和反馈色。AppKit 滚动条按窗口状态和对比度绘制。 | 附件、面板边界、原生 Transcript。调用方维护命中、焦点、尺寸和滚动状态。 |
| [LightningIconView / LightningBrandIconView](../../Zivvi/DesignSystem/LightningIcons.swift) · [ProviderLogo](../../Zivvi/DesignSystem/SymbolIcons.swift) · [BrandMark / BrandMotionView / BrandStateIconView](../../Zivvi/DesignSystem/BrandMotion.swift) · [BrandCopy](../../Zivvi/DesignSystem/BrandCopy.swift) | 功能或品牌角色、模板图标尺寸、方向性及品牌状态。服务商标记保留资产配色。 | 工具栏、模型菜单、欢迎页、会话运行状态。Feature 选择展示角色，按[图标](ICONOGRAPHY.md)与[动效](MOTION.md)规范使用。 |
| [FlatSurfaces](../../Zivvi/DesignSystem/FlatSurfaces.swift) · [ZivviDivider](../../Zivvi/DesignSystem/ZivviDivider.swift) · [ZivviTypography](../../Zivvi/DesignSystem/ZivviTypography.swift) · [MarkdownStyle](../../Zivvi/DesignSystem/MarkdownStyle.swift) | 输入焦点边框、功能表面、单物理像素分隔线、文字角色与 Markdown Profile。 | 通用输入、浮层和设置分隔。聊天及文件使用各自的 Markdown Profile，普通分组平铺。 |

Feature 内复用入口包括 [SettingsControls](../../Zivvi/Features/Settings/SettingsControls.swift) 中的分组、分隔线、紧凑行和 `FlatPanelPicker`（绑定选项、说明及菜单最大高度），以及 [Transcript 用户消息表面与徽标](../../Zivvi/Features/Transcript/UserMessageSurface.swift)（按消息状态传入显示、最大宽度与徽标避让）。前者由设置页注入 `settingsCompactRows`，后者由对话视图解释消息状态。

图片与视频附件共用[缩略图占位和移除操作](../../Zivvi/Features/Attachments/AttachmentThumbnailControls.swift)。调用方提供文件名、可见状态、焦点绑定和移除回调，并负责自己的预览或播放动作。会话标签和附件等稳定行内操作可复用 [`revealedAction`](../../Zivvi/DesignSystem/HoverFeedback.swift)，隐藏时保留布局和键盘焦点目标，关闭指针命中。文件标签的未保存标记保持专用行为。

## 按钮样式契约

- `quiet` 常态透明，`outlined` 用 `surface` 和普通边框，`prominent` 用 `selected` 和强调边框。三种处理方式的底色依次为启用且允许的按下、打开、选中、启用且允许的悬停、常态。选中底色可定制；打开使用 `selected`。
- `brandProminent` 用于工作台首页主要操作。底色为品牌黄、前景为深色，启用时按下和悬停分别使用 14% 和 7% 的深色叠层，按下优先。开启及选中参数不参与这一路径。Composer 发送按钮沿用其专用样式。
- 自定义键盘焦点描边优先于指定描边和处理方式的默认描边。禁用控件以 45% 不透明度显示，禁用时停用按下、悬停及自定义焦点高亮。普通及描边按钮按危险角色使用错误前景色，强调按钮使用其配套前景色。
- 同一行中的按钮可以共用样式配置。尺寸、圆角和可见命中范围按同一操作组选择，图标图形与操作框分别核对。
