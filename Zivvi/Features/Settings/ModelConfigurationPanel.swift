import SwiftUI
import AgentRuntimeCore
import OrchestrationCore

enum ReasoningLevelLabel {
    static func text(for level: String) -> String {
        switch level {
        case "off": String(localized: "关闭", comment: "Reasoning disabled")
        case "minimal": String(localized: "最低", comment: "Minimal reasoning effort")
        case "low": String(localized: "低", comment: "Low reasoning effort")
        case "medium": String(localized: "中", comment: "Medium reasoning effort")
        case "high": String(localized: "高", comment: "High reasoning effort")
        case "xhigh": String(localized: "极高", comment: "Extra-high reasoning effort")
        default: level
        }
    }
}

struct ModelConfigurationPanel: View {
    let workspace: WorkspaceController
    let reference: SessionReference
    @Binding var saving: Bool
    let close: () -> Void
    let width: CGFloat
    let opensHandoff: Bool
    let settings: AppSettings?
    @Environment(\.zivviTypography) private var typography
    @State private var modelKey: String
    @State private var thinking = ModelReasoningChoice(nil)
    @State private var thinkingModelID: String?
    @State private var showsReasoningMenu = false
    @State private var models: [RuntimeModel] = []
    @State private var browsing = ModelPickerBrowsingPosition()
    @State private var browsingCatalogue: ModelCatalogueID?
    @State private var modelSearch = ""
    @State private var levels: [ModelReasoningChoice] = []
    @State private var modelError: String?
    @State private var modelNeedsLogin = false
    @State private var levelNeedsLogin = false
    @State private var modelReadNeeded = false
    @State private var levelReadNeeded = false
    @State private var forceModelRead = false
    @State private var forceLevelRead = false
    @State private var loginRequest: ModelRequest?
    @State private var resumesLevels = false
    @State private var levelError: (request: LevelRequest, detail: String)?
    @State private var saveError: String?
    @State private var changingOption: Data?
    @State private var optionError: String?
    @State private var loadedModelRequest: ModelRequest?
    @State private var loadedLevelRequest: LevelRequest?
    @State private var reloadModels = 0
    @State private var reloadLevels = 0
    private let guidedHandoff: GuidanceHandoffRoute?
    private let handoffPresentation: ((GuidanceHandoffRoute, Bool) async -> Void)?
    @State private var handoffPreview: SessionHandoffPreview?
    @State private var stagedRuntimeID: String?
    @State private var handoffContext = ""
    @State private var handoffDraft: SessionHandoffDraft?
    @State private var omitHistory = false
    @State private var editingHandoff = false
    @FocusState private var focusedModel: String?

    private var currentReference: SessionReference {
        workspace.state.sessions.first(where: { $0.id == reference.id }) ?? reference
    }
    private var currentRuntimeID: String { currentReference.runtimeID }
    private var catalogueRuntimeID: String { stagedRuntimeID ?? currentRuntimeID }
    private var selection: RuntimeSelection? {
        stagedRuntimeID == nil ? currentReference.pendingSelection ?? currentReference.selection : nil
    }
    private var selectedModel: RuntimeModel? { loadingModels ? nil : models.first { $0.identity == modelKey } }
    private var preferences: WorkspaceModelPreferences { workspace.modelPreferences(forRuntime: catalogueRuntimeID) }
    private var searchTerm: String { modelSearch.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selectedScope: ModelPickerScope { browsing.selectedScope(query: searchTerm) }
    private var isCurrentSession: Bool { workspace.state.selectedSessionID == reference.id }
    private var runtimeAvailable: Bool { workspace.isRuntimeAvailable(catalogueRuntimeID) }
    private var canSwitchAgent: Bool {
        workspace.canSwitchDraftAgent(for: currentReference)
    }
    private var displayedRuntimeIDs: [String] {
        guard canSwitchAgent || handoffPreview != nil && !editingHandoff else { return [currentRuntimeID] }
        let available = workspace.availableRuntimeIDs
        return available.contains(currentRuntimeID) ? available : [currentRuntimeID] + available
    }
    private var modelRequest: ModelRequest {
        .init(catalogue: .init(runtimeID: catalogueRuntimeID, staged: stagedRuntimeID != nil),
              revision: stagedRuntimeID == nil ? workspace.execution(for: reference.id)?.session?.configurationRevision : nil,
              configurationRevision: settings?.acpConfigurationRevision(for: catalogueRuntimeID),
              waitsForSessionOperation: stagedRuntimeID == nil && workspace.isOperating(on: reference.id),
              retry: reloadModels)
    }
    private var loadingModels: Bool { loadedModelRequest != modelRequest }
    private var levelRequest: LevelRequest { .init(catalogue: modelRequest, model: selectedModel, retry: reloadLevels) }
    private var effectiveContext: String { omitHistory ? "" : handoffContext }
    private var effectiveDraft: SessionHandoffDraft? {
        var draft = handoffDraft
        draft?.omitsHistory = omitHistory
        return draft
    }
    private var canSave: Bool {
        guard !saving, !workspace.isOperating(on: reference.id) else { return false }
        if editingHandoff { return handoffPreview != nil }
        guard !loadingModels, modelError == nil, !modelReadNeeded, runtimeAvailable else { return false }
        if handoffPreview != nil || stagedRuntimeID != nil {
            return stagedRuntimeID != nil &&
                (selectedModel == nil || loadedLevelRequest == levelRequest)
        }
        return selectedModel != nil && loadedLevelRequest == levelRequest
    }

    init(workspace: WorkspaceController, reference: SessionReference, saving: Binding<Bool>, width: CGFloat,
         opensHandoff: Bool = false, settings: AppSettings? = nil,
         guidedHandoff: GuidanceHandoffRoute? = nil,
         handoffPresentation: ((GuidanceHandoffRoute, Bool) async -> Void)? = nil,
         close: @escaping () -> Void) {
        self.guidedHandoff = guidedHandoff
        self.handoffPresentation = handoffPresentation
        self.workspace = workspace
        self.reference = reference
        _saving = saving
        self.width = width
        self.opensHandoff = opensHandoff
        self.settings = settings
        self.close = close
        _editingHandoff = State(initialValue: opensHandoff)
        let selection = reference.pendingSelection ?? reference.selection
        _modelKey = State(initialValue: selection.map(\.modelIdentity) ?? "")
    }

    var body: some View {
        let catalogueRequest = modelRequest
        let request = levelRequest
        VStack(alignment: .leading, spacing: 10) {
            if let loginRequest, let settings {
                ACPAuthenticationView(settings: settings, agentID: loginRequest.catalogue.runtimeID,
                                      agentName: workspace.runtimeDisplayName(for: loginRequest.catalogue.runtimeID)) {
                    let sameTarget = isCurrentSession && modelRequest.catalogue == loginRequest.catalogue
                    self.loginRequest = nil
                    if sameTarget {
                        requestModelRead()
                        if resumesLevels { requestLevelRead() }
                    }
                } onCancel: {
                    self.loginRequest = nil
                }
            } else {
                pickerContent
            }
        }
        .buttonStyle(FlatControlButtonStyle())
        .anchoredPopoverCard(width: width)
        .interactiveDismissDisabled(saving || showsReasoningMenu || changingOption != nil)
        .onKeyPress(.escape) {
            guard showsReasoningMenu else { return .ignored }
            showsReasoningMenu = false
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(handoffPreview == nil ? Text("智能体与模型") : Text("交接上下文"))
        .accessibilityIdentifier("model-configuration-panel")
        .task { if opensHandoff { openHandoff(editing: true) } }
        .task(id: guidedHandoff) {
            guard let route = guidedHandoff else { return }
            guard currentReference.activeHistorySegment == route.segment else {
                await handoffPresentation?(route, false)
                return
            }
            if !(await prepareHandoff(editing: false)), !Task.isCancelled { await handoffPresentation?(route, false) }
        }
        .task(id: LoadTaskID(request: catalogueRequest, allowsRead: loginRequest == nil)) {
            if loginRequest == nil { await loadModels(catalogueRequest) }
        }
        .task(id: LoadTaskID(request: request, allowsRead: loginRequest == nil)) {
            if loginRequest == nil { await loadLevels(request) }
        }
        .onChange(of: request) { showsReasoningMenu = false }
        .onChange(of: searchTerm) { previous, new in
            if previous.isEmpty || new.isEmpty { browsing.scopeWhileSearching = nil }
            browsing.topModelID = nil
        }
    }

    private func configurationOptions(_ options: [RuntimeSessionConfigurationOption], controller: SessionController) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            ZivviDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    ForEach(options) { entry in
                        HStack {
                            switch entry {
                            case .boolean(let option):
                                Toggle(isOn: Binding(get: { option.value }, set: { value in
                                    applyOption(option.identity, controller: controller) {
                                        try await controller.setBooleanOption(option.id, value: value)
                                    }
                                })) {
                                    optionLabel(option.name, description: option.description)
                                }
                                .toggleStyle(.switch)
                            case .select(let option):
                                selectOption(option, controller: controller)
                            }
                            if changingOption == entry.id {
                                FlatProgressView().controlSize(.small).accessibilityLabel("正在应用会话配置")
                            }
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 200)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(saving || changingOption != nil || controller.commandPending ||
                      controller.connection != .connected || workspace.isOperating(on: reference.id))
            if let optionError {
                Text(verbatim: optionError).foregroundStyle(ZivviTheme.errorText)
            }
        }
    }

    private func optionLabel(_ name: String, description: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: name)
            if let description {
                Text(verbatim: description).zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
            }
        }
    }

    private func selectOption(_ option: RuntimeSelectOption, controller: SessionController) -> some View {
        let choice = option.selectedChoice
        let selected = choice?.name ?? option.value
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                optionLabel(option.name, description: option.description)
                Spacer(minLength: ZivviSpacing.dialogItemGap)
                if option.choices.isEmpty {
                    Text(verbatim: selected).foregroundStyle(ZivviTheme.secondaryText)
                } else {
                    Menu {
                        if let groups = option.groups {
                            ForEach(groups) { group in
                                Section {
                                    selectChoices(group.choices, option: option, controller: controller)
                                } header: {
                                    Text(verbatim: group.name)
                                }
                            }
                        } else {
                            selectChoices(option.choices, option: option, controller: controller)
                        }
                    } label: {
                        (selected.isEmpty ? Text("空字符串") : Text(verbatim: selected))
                            .lineLimit(2)
                    }
                    .menuOrder(.fixed)
                    .frame(maxWidth: 180)
                    .accessibilityLabel(Text(verbatim: option.name))
                    .accessibilityValue(Text(verbatim: selected))
                }
            }
            if let description = choice?.description {
                Text(verbatim: description).zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
            }
        }
    }

    private func selectChoices(_ choices: [RuntimeSelectOption.Choice], option: RuntimeSelectOption,
                               controller: SessionController) -> some View {
        ForEach(choices) { choice in
            let selected = choice.id == option.selectedChoice?.id
            Button {
                applyOption(option.identity, controller: controller) {
                    try await controller.setSelectOption(option.id, value: choice.value)
                }
            } label: {
                if selected {
                    Label {
                        Text(verbatim: choice.name)
                    } icon: {
                        LightningIconView(.checkmark, size: 13)
                    }
                } else {
                    Text(verbatim: choice.name)
                }
            }
            .disabled(selected)
            .help(Text(verbatim: choice.description ?? ""))
        }
    }

    @ViewBuilder private var pickerContent: some View {
        if !editingHandoff { agentControls }
        if handoffPreview == nil, stagedRuntimeID == nil, let source = currentReference.modelSource, source != .session {
            if source == .global && currentReference.pendingSelection == nil && currentReference.selection == nil {
                Text("来源：全局 · 跟随 Agent 默认").zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
            } else {
                Text(source.detail).zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
            }
        }
        if !editingHandoff {
            catalogue
                .disabled(saving)
                .onChange(of: modelKey) { saveError = nil }
        }
        if !editingHandoff, handoffPreview == nil, stagedRuntimeID == nil,
           let controller = workspace.execution(for: reference.id),
           let options = controller.session?.additionalConfigurationOptions, !options.isEmpty {
            configurationOptions(options, controller: controller)
        }
        if let handoffPreview {
            if !editingHandoff { ZivviDivider() }
            HandoffContextEditor(preview: handoffPreview,
                                 target: editingHandoff || stagedRuntimeID != nil
                                     ? workspace.runtimeDisplayName(for: catalogueRuntimeID) : nil,
                                 draft: $handoffDraft, context: $handoffContext, omitHistory: $omitHistory)
                .disabled(saving)
        }
        if let saveError {
            Text(saveError).foregroundStyle(ZivviTheme.errorText)
        }
        if handoffPreview != nil { ZivviDivider() }
        actions
    }

    private func applyOption(_ id: Data, controller: SessionController, action: @escaping () async throws -> Void) {
        guard isCurrentSession, changingOption == nil, !saving, !workspace.isOperating(on: reference.id),
              controller.connection == .connected, !controller.commandPending else { return }
        changingOption = id
        optionError = nil
        Task {
            defer { changingOption = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { optionError = (error as? RuntimeFailure)?.detail ?? error.localizedDescription }
        }
    }

    private var selectableGuidanceRoute: GuidanceHandoffRoute? {
        guard !saving, isCurrentSession, let route = guidedHandoff,
              route.displaysAlternatives(for: currentReference, prepared: handoffPreview != nil,
                                         editing: editingHandoff, displayed: displayedRuntimeIDs) else { return nil }
        return route
    }

    private var agentControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                FlatSegmentedControl(title: "智能体", values: displayedRuntimeIDs,
                                     selection: Binding(get: { catalogueRuntimeID }, set: switchRuntime),
                                     readOnly: !canSwitchAgent && (handoffPreview == nil || editingHandoff)) { runtimeID in
                    CodingAgentLabel(runtimeID: runtimeID, displayName: workspace.runtimeDisplayName(for: runtimeID),
                                     agents: workspace.acpAgents)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityIdentifier("model-picker-agent")
            .task(id: selectableGuidanceRoute) {
                if let route = selectableGuidanceRoute { await handoffPresentation?(route, true) }
            }
            if currentReference.hasBoundRuntime && handoffPreview == nil {
                HStack {
                    if workspace.availableRuntimeIDs.contains(where: { $0 != currentRuntimeID }) {
                        Button("切换智能体…") { openHandoff(editing: false) }
                    }
                    if currentReference.handoff?.delivered == false {
                        Button("交接上下文…") { openHandoff(editing: true) }
                    }
                }
                .disabled(workspace.handoffBlockReason(for: reference.id) != nil)
            }
        }
        .disabled(saving)
    }

    @ViewBuilder private var catalogue: some View {
        if !runtimeAvailable {
            Text("此会话的智能体当前不可用。").foregroundStyle(.secondary)
        } else if loadingModels, browsingCatalogue != modelRequest.catalogue || models.isEmpty {
            FlatProgressView("正在读取模型…").controlSize(.small)
        } else if let modelError {
            Text(modelError).foregroundStyle(.secondary)
            if modelNeedsLogin, settings != nil {
                Button("登录…") { resumesLevels = false; loginRequest = modelRequest }
            } else {
                Button("重试读取模型", action: requestModelRead)
            }
        } else if modelReadNeeded {
            Button("读取模型", action: requestModelRead)
        } else if models.isEmpty {
            Text("此 Agent 未提供可选模型列表，或需先检查连接与认证配置。").foregroundStyle(.secondary)
            Button("重新读取", action: requestModelRead)
        } else {
            let catalogue = pickerCatalogue
            let rows = catalogue.rows(scope: selectedScope, query: searchTerm)
            modelSearchControls
            if rows.isEmpty {
                Text(searchTerm.isEmpty ? "暂无可显示的模型。请在智能体设置中调整模型可见性。" : "未找到匹配的模型。")
                    .foregroundStyle(.secondary)
                if selectedScope == .favorites {
                    Button("查看全部可见模型") { setScope(.all) }
                }
            } else {
                modelRows(rows, favorites: catalogue.favorites)
            }
            reasoning(selectedShown: rows.contains { $0.identity == modelKey })
        }
    }

    private var pickerCatalogue: ModelPickerCatalogue {
        var retainedIDs: Set<String> = [modelKey]
        if let selection { retainedIDs.insert(selection.modelIdentity) }
        return ModelPickerCatalogue(models: models, preferences: preferences, retaining: retainedIDs)
    }

    private var modelSearchControls: some View {
        let horizontal = width >= 25 * typography.pointSize(for: .callout)
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        return layout {
            TextField("搜索模型…", text: $modelSearch)
                .flatInputSurface()
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("model-picker-search")
            FlatSegmentedControl(title: "模型范围", values: ModelPickerScope.allCases,
                                 selection: Binding(get: { selectedScope }, set: setScope)) { option in
                Text(option.title)
            }
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("model-picker-scope")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("模型")
    }

    private func setScope(_ value: ModelPickerScope) {
        if searchTerm.isEmpty { browsing.scope = value }
        else { browsing.scopeWhileSearching = value }
        browsing.topModelID = nil
    }

    private func modelRows(_ displayed: [RuntimeModel], favorites: Set<String>) -> some View {
        let duplicates = Set(Dictionary(grouping: displayed) { [$0.provider, $0.name] }
            .filter { $0.value.count > 1 }.keys)
        let showsProvider = !RuntimeAgentProfile.isACPRuntimeID(catalogueRuntimeID)
        let hasSubtitle = showsProvider || !duplicates.isEmpty
        let rowHeight = hasSubtitle
            ? ceil((typography.pointSize(for: .callout) + typography.pointSize(for: .caption)) * 1.25 + 8)
            : ceil(typography.pointSize(for: .callout) * 1.25 + 12)
        let listHeight = CGFloat(min(6, displayed.count)) * (rowHeight + 2) - 2
        return ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(displayed, id: \.identity) { model in
                    Button { modelKey = model.identity } label: {
                        PickerModelRow(model: model, selected: model.identity == modelKey, favorite: favorites.contains(model.identity),
                                       showsProvider: showsProvider,
                                       showsID: duplicates.contains([model.provider, model.name]))
                            .padding(.horizontal, 8)
                            .frame(height: rowHeight)
                    }
                    .buttonStyle(FlatControlButtonStyle(isSelected: model.identity == modelKey,
                                                      hasKeyboardFocus: focusedModel == model.identity, inset: false))
                    .disabled(loadingModels)
                    .focused($focusedModel, equals: model.identity)
                    .accessibilityAddTraits(model.identity == modelKey ? .isSelected : [])
                    .accessibilityIdentifier("model-picker-row-\(model.identity)")
                }
            }
            .scrollTargetLayout()
        }
        .frame(height: listHeight)
        .scrollPosition(id: $browsing.topModelID, anchor: .top)
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("model-picker")
        .onMoveCommand { direction in
            guard !loadingModels, let focusedModel, let index = displayed.firstIndex(where: { $0.identity == focusedModel }),
                  direction == .up || direction == .down else { return }
            let next = index + (direction == .down ? 1 : -1)
            guard displayed.indices.contains(next) else { return }
            let id = displayed[next].identity
            modelKey = id
            browsing.topModelID = id
            self.focusedModel = id
        }
    }

    private func reasoning(selectedShown: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !selectedShown, let selectedModel {
                let snapshot = ModelPresentation.snapshot(selectedModel)
                let name = snapshot.map { "\($0.name) (\($0.displayDate))" } ?? selectedModel.name
                Text(verbatim: name).zivviFont(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("推理强度").fontWeight(.medium).fixedSize()
                reasoningOptions
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var reasoningOptions: some View {
        if loadingModels {
            FlatProgressView("正在读取模型…").controlSize(.small)
        } else if selectedModel == nil {
            Text(stagedRuntimeID != nil ? "使用目标智能体的默认模型。" :
                 selection == nil ? "请先选择模型。" : "已保存的模型当前不可用，请从列表中重新选择。")
                .foregroundStyle(.secondary)
        } else if let levelError, levelError.request == levelRequest {
            VStack(alignment: .leading, spacing: 4) {
                Text(levelError.detail).foregroundStyle(.secondary)
                if levelNeedsLogin, settings != nil {
                    Button("登录…") { resumesLevels = true; loginRequest = modelRequest }
                } else {
                    Button("重试读取推理强度", action: requestLevelRead)
                }
            }
        } else if levelReadNeeded {
            Button("读取推理强度", action: requestLevelRead)
        } else if loadedLevelRequest != levelRequest {
            FlatProgressView("正在读取推理强度…").controlSize(.small)
        } else if levels.isEmpty {
            Text("运行时默认").foregroundStyle(.secondary)
        } else {
            ViewThatFits(in: .horizontal) {
                FlatSegmentedControl(title: "推理强度", values: [ModelReasoningChoice(nil)] + levels, selection: $thinking) {
                    levelTitle($0, compact: true).accessibilityLabel(levelTitle($0))
                }
                reasoningMenu
            }
            .accessibilityIdentifier("thinking-picker")
        }
    }

    private var reasoningMenu: some View {
        let request = levelRequest
        return FlatMenu(width: 180, triggerTreatment: .outlined, restoresTriggerFocus: true,
                        presentation: $showsReasoningMenu) {
            HStack(spacing: 4) {
                levelTitle(thinking).lineLimit(1)
                FlatDisclosureChevron(.down)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        } content: { select in
            FlatMenuItems(items: ([ModelReasoningChoice(nil)] + levels).map { level in
                FlatMenuItem(id: level, title: levelTitle(level), selected: level == thinking) {
                    select {
                        guard request == levelRequest, loadedLevelRequest == request else { return }
                        thinking = level
                    }
                }
            })
        }
        .accessibilityLabel("推理强度")
        .accessibilityValue(Text("\(levelTitle(thinking))，\(showsReasoningMenu ? Text("已展开") : Text("已折叠"))"))
    }

    private func levelTitle(_ choice: ModelReasoningChoice, compact: Bool = false) -> Text {
        guard let level = choice.value else { return Text(compact ? "默认" : "运行时默认") }
        if level.isEmpty { return Text("空字符串") }
        return Text(verbatim: ReasoningLevelLabel.text(for: level))
    }

    private var actions: some View {
        HStack {
            if handoffPreview != nil {
                Toggle("不携带历史", isOn: $omitHistory)
                    .toggleStyle(.checkbox)
                    .zivviFont(.caption)
                    .disabled(saving)
            }
            if saving { FlatProgressView().controlSize(.small) }
            Spacer()
            Button("取消", role: .cancel, action: close)
                .keyboardShortcut(.cancelAction)
                .disabled(saving)
            Button(handoffPreview != nil ? "保存交接" : "保存", action: save)
                .buttonStyle(FlatControlButtonStyle(treatment: .prominent)).disabled(!canSave)
        }
    }

    private struct ModelCatalogueID: Equatable {
        let runtimeID: String
        let staged: Bool
    }

    private struct LoadTaskID<Request: Equatable>: Equatable {
        let request: Request
        let allowsRead: Bool
    }

    private struct ModelRequest: Equatable {
        let catalogue: ModelCatalogueID
        let revision: Int?
        let configurationRevision: Int?
        let waitsForSessionOperation: Bool
        let retry: Int
    }

    private struct LevelRequest: Equatable {
        let catalogue: ModelRequest
        let model: RuntimeModel?
        let retry: Int
    }

    private func switchRuntime(to nextRuntimeID: String) {
        guard !saving, nextRuntimeID != catalogueRuntimeID,
              canSwitchAgent || (handoffPreview != nil && !editingHandoff) else { return }
        stagedRuntimeID = nextRuntimeID == currentRuntimeID ? nil : nextRuntimeID
        if stagedRuntimeID == nil {
            modelKey = selection.map(\.modelIdentity) ?? ""
        } else {
            modelKey = preferences.defaultModel?.identity ?? ""
        }
        models = []
        levels = []
        thinking = ModelReasoningChoice(nil)
        thinkingModelID = nil
        modelSearch = ""
        modelError = nil
        levelError = nil
        saveError = nil
        loadedLevelRequest = nil
        forceModelRead = false
        forceLevelRead = false
        reloadModels += 1
    }

    private func save() {
        guard canSave, isCurrentSession else { return }
        saving = true
        saveError = nil
        let targetRuntimeID = stagedRuntimeID
        let model = selectedModel
        let selection = model.map { RuntimeSelection(provider: $0.provider, modelID: $0.modelID, thinking: thinking.value) }
        Task {
            defer { saving = false }
            do {
                let saved: Bool
                if editingHandoff {
                    saved = await workspace.updateHandoffContext(effectiveContext, draft: effectiveDraft, for: reference.id)
                } else if let handoffPreview, let targetRuntimeID {
                    saved = try await workspace.commitHandoff(handoffPreview, to: targetRuntimeID, selection: selection,
                                                               modelName: model?.name, context: effectiveContext,
                                                               draft: effectiveDraft, for: reference.id)
                } else if let targetRuntimeID {
                    saved = await workspace.setSessionRuntime(targetRuntimeID, selection: selection,
                                                             modelName: model?.name, for: reference.id)
                } else if let selection {
                    saved = await workspace.saveSelection(selection, name: model?.name, for: reference.id)
                } else { return }
                guard isCurrentSession else { return }
                if saved { close() }
                else {
                    let fallback = targetRuntimeID != nil && handoffPreview == nil
                        ? String(localized: "暂时无法切换智能体，请重试。")
                        : String(localized: "暂时无法应用模型配置，请重试。")
                    saveError = workspace.storageError ?? workspace.error ?? fallback
                }
            } catch {
                saveError = (error as? RuntimeFailure)?.detail ?? String(localized: "无法保存交接历史，请重试。")
            }
        }
    }

    private func openHandoff(editing: Bool) {
        Task { _ = await prepareHandoff(editing: editing) }
    }

    private func prepareHandoff(editing: Bool) async -> Bool {
        guard !saving else { return false }
        let origin = currentReference.activeHistorySegment
        saving = true
        defer { saving = false }
        saveError = nil
        do {
            let preview = try await workspace.prepareHandoff(for: reference.id)
            guard !Task.isCancelled, isCurrentSession, currentReference.activeHistorySegment == origin else { return false }
            editingHandoff = editing
            let pending = currentReference.handoff.flatMap { $0.delivered ? nil : $0 }
            handoffContext = pending?.context ?? ""
            handoffDraft = pending == nil ? preview.draft : pending?.draft
            omitHistory = handoffDraft?.omitsHistory ?? (pending?.context.isEmpty ?? false)
            handoffPreview = preview
            return true
        } catch {
            saveError = (error as? RuntimeFailure)?.detail ?? String(localized: "无法读取交接历史，请重试。")
            return false
        }
    }

    private func requestModelRead() {
        forceModelRead = true
        reloadModels += 1
    }

    private func requestLevelRead() {
        forceLevelRead = true
        reloadLevels += 1
    }

    private func loadModels(_ request: ModelRequest) async {
        guard !opensHandoff, runtimeAvailable, !request.waitsForSessionOperation, request == modelRequest else { return }
        modelError = nil
        modelNeedsLogin = false
        modelReadNeeded = false
        let explicitRead = forceModelRead || settings == nil
        forceModelRead = false
        do {
            let catalogue: [RuntimeModel]
            if explicitRead {
                catalogue = request.catalogue.staged ? try await workspace.modelCatalogue(forRuntime: request.catalogue.runtimeID)
                    : try await workspace.modelCatalogue(for: reference.id)
            } else if !request.catalogue.staged, let connected = try await workspace.connectedSessionModelCatalogue(for: reference.id) {
                catalogue = connected
            } else if let cached = settings?.cachedACPModelOptions(for: request.catalogue.runtimeID) {
                catalogue = cached.models
            } else {
                if !Task.isCancelled, isCurrentSession, request == modelRequest {
                    modelReadNeeded = true
                    loadedModelRequest = request
                }
                return
            }
            guard !Task.isCancelled, isCurrentSession, request == modelRequest else { return }
            var seen: Set<String> = []
            models = catalogue.filter { seen.insert($0.identity).inserted }
            loadedModelRequest = request
            if selectedModel == nil { modelKey = "" }
            browsing.update(catalogue: pickerCatalogue, sameCatalogue: browsingCatalogue == request.catalogue,
                            query: searchTerm, selectedModelID: selectedModel?.identity)
            browsingCatalogue = request.catalogue
        } catch {
            guard !Task.isCancelled, isCurrentSession, request == modelRequest else { return }
            modelNeedsLogin = (error as? RuntimeFailure)?.kind == .authentication
            modelError = (error as? RuntimeFailure)?.detail ?? String(localized: "模型目录读取失败，请检查连接设置。")
            loadedModelRequest = request
        }
    }

    private func loadLevels(_ request: LevelRequest) async {
        guard !Task.isCancelled, !request.catalogue.waitsForSessionOperation, levelRequest == request else { return }
        loadedLevelRequest = nil
        levelError = nil
        levelNeedsLogin = false
        levelReadNeeded = false
        guard runtimeAvailable, let model = request.model else { return }
        let explicitRead = forceLevelRead || settings == nil
        forceLevelRead = false
        do {
            let availableLevels: [String]
            if explicitRead {
                availableLevels = request.catalogue.catalogue.staged
                    ? try await workspace.configurationOptions(forRuntime: request.catalogue.catalogue.runtimeID, model: model).thinkingLevels
                    : try await workspace.thinkingLevels(for: reference.id, model: model)
            } else if !request.catalogue.catalogue.staged,
                      let connected = try await workspace.connectedSessionThinkingLevels(for: reference.id, model: model) {
                availableLevels = connected
            } else if let cached = settings?.cachedACPModelOptions(for: request.catalogue.catalogue.runtimeID, model: model) {
                availableLevels = cached.thinkingLevels
            } else {
                if !Task.isCancelled, isCurrentSession, levelRequest == request { levelReadNeeded = true }
                return
            }
            guard !Task.isCancelled, isCurrentSession, levelRequest == request else { return }
            levels = ModelReasoningChoice.advertised(availableLevels)
            let saved = ModelReasoningChoice(selection.flatMap { $0.modelIdentity == model.identity ? $0.thinking : nil })
            if thinkingModelID != model.identity || (thinking.value != nil && !levels.contains(thinking)) {
                thinking = levels.contains(saved) ? saved : ModelReasoningChoice(nil)
            }
            thinkingModelID = model.identity
            loadedLevelRequest = request
        } catch {
            guard !Task.isCancelled, isCurrentSession, levelRequest == request else { return }
            levelNeedsLogin = (error as? RuntimeFailure)?.kind == .authentication
            levelError = (request, (error as? RuntimeFailure)?.detail ?? String(localized: "推理强度读取失败，请重试。"))
        }
    }
}

struct ModelReasoningChoice: Hashable {
    let value: String?

    init(_ value: String?) { self.value = value }

    static func == (lhs: Self, rhs: Self) -> Bool {
        RuntimeConfigurationID.matches(lhs.value, rhs.value)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(value.map { Data($0.utf8) })
    }

    static func advertised(_ levels: [String]) -> [Self] {
        var seen = Set<Self>()
        return levels.map(Self.init).filter { seen.insert($0).inserted }
    }
}

enum ModelPickerScope: CaseIterable {
    case favorites, all

    var title: LocalizedStringKey { self == .favorites ? "收藏" : "全部" }
}

struct ModelPickerCatalogue {
    let visible: [RuntimeModel]
    let favorites: Set<String>
    let retained: Set<String>

    init(models: [RuntimeModel], preferences: WorkspaceModelPreferences, retaining: Set<String>) {
        visible = preferences.pickerModels(from: models, keeping: retaining, showAll: true)
        favorites = Set(preferences.favorites.map(\.identity)).subtracting(preferences.hiddenModelIdentities)
        retained = retaining
    }

    var initialScope: ModelPickerScope {
        visible.contains { favorites.contains($0.identity) } ? .favorites : .all
    }

    func rows(scope: ModelPickerScope, query: String) -> [RuntimeModel] {
        let matches = visible.filter { ModelPresentation.matches($0, query: query) }
        return matches.filter { favorites.contains($0.identity) }
            + matches.filter { !favorites.contains($0.identity) && (scope == .all || retained.contains($0.identity)) }
    }
}

struct ModelPickerBrowsingPosition {
    var scope: ModelPickerScope = .favorites
    var scopeWhileSearching: ModelPickerScope?
    var topModelID: String?

    func selectedScope(query: String) -> ModelPickerScope {
        query.isEmpty ? scope : scopeWhileSearching ?? .all
    }

    mutating func update(catalogue: ModelPickerCatalogue, sameCatalogue: Bool, query: String, selectedModelID: String?) {
        if !sameCatalogue {
            scope = catalogue.initialScope
            scopeWhileSearching = nil
        }
        let rows = catalogue.rows(scope: selectedScope(query: query), query: query)
        if sameCatalogue {
            guard let topModelID, !rows.contains(where: { $0.identity == topModelID }) else { return }
        }
        topModelID = rows.first { $0.identity == selectedModelID }?.identity ?? rows.first?.identity
    }
}

private struct PickerModelRow: View {
    let model: RuntimeModel
    let selected: Bool
    let favorite: Bool
    let showsProvider: Bool
    let showsID: Bool

    private var subtitle: String? {
        let provider = ModelPresentation.providerName(model.provider)
        switch (showsProvider, showsID) {
        case (true, true): return "\(provider) · \(model.modelID)"
        case (true, false): return provider
        case (false, true): return model.modelID
        case (false, false): return nil
        }
    }

    var body: some View {
        let snapshot = ModelPresentation.snapshot(model)
        HStack(spacing: 8) {
            ProviderLogo(provider: model.provider, model: model.name)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(verbatim: snapshot?.name ?? model.name).lineLimit(1).truncationMode(.middle)
                    if let snapshot {
                        Text(verbatim: snapshot.displayDate)
                            .zivviFont(.caption2, design: .monospaced)
                            .foregroundStyle(ZivviTheme.secondaryText)
                            .padding(.horizontal, 5)
                            .flatSurface(ZivviTheme.mutedSurface, radius: 8)
                            .shadow(color: .black.opacity(0.07), radius: 1, y: 1)
                            .fixedSize()
                    }
                }
                if let subtitle {
                    Text(verbatim: subtitle)
                        .lineLimit(1).truncationMode(.middle)
                        .zivviFont(.caption).foregroundStyle(ZivviTheme.secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            LightningIconView(.starFill, size: 12)
                .opacity(favorite ? 1 : 0)
            LightningIconView(.checkmark, size: 12)
                .opacity(selected ? 1 : 0)
        }
        .help("\(model.name) · \(model.id)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: showsProvider
            ? "\(model.name) · \(ModelPresentation.providerName(model.provider)) · \(model.id)"
            : "\(model.name) · \(model.modelID)"))
        .accessibilityValue(favorite ? Text("收藏") : Text(""))
    }
}
