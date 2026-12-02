import AppKit
import SwiftUI
import AgentRuntimeCore
import OrchestrationCore

@MainActor @Observable final class ModelDirectoryState {
    enum LoadStatus: Equatable {
        case unchecked, loading, ready, outdated, failed(String)
    }

    enum LoadResult {
        case options(RuntimeConfigurationOptions), models([RuntimeModel]), failed(String, authenticationRequired: Bool = false)
    }

    enum SaveSource: Hashable {
        case defaultModel, model(String)
    }

    struct SaveFailure: Equatable {
        let id = UUID()
        let source: SaveSource
        let message: String
    }

    var search = ""
    var scope: ModelSettingsScope = .all
    private(set) var successfulReadAt: Date?
    private(set) var modelSelectionDeclared: Bool?
    private(set) var sampleModeCount: Int?
    private(set) var authenticationRequired = false
    private(set) var models: [RuntimeModel] = []
    var saveFailure: SaveFailure?
    private var pendingRequest: (revision: Int, id: UUID?)?
    private var settledRevision: Int?
    private var settledStatus: LoadStatus = .unchecked

    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    func loadStatus(for configurationRevision: Int) -> LoadStatus {
        if pendingRequest?.revision == configurationRevision { return .loading }
        if let settledRevision, settledRevision != configurationRevision { return .outdated }
        return settledStatus
    }

    func needsAuthentication(for configurationRevision: Int) -> Bool {
        settledRevision == configurationRevision && authenticationRequired
    }

    func beginLoad(revision: Int, requestID: UUID? = nil) {
        pendingRequest = (revision, requestID)
    }

    func finishLoad(_ result: LoadResult, requested revision: Int, current configurationRevision: Int, requestID: UUID? = nil) {
        guard pendingRequest?.revision == revision, configurationRevision == revision,
              pendingRequest?.id == requestID else { return }
        pendingRequest = nil
        settledRevision = revision
        authenticationRequired = false
        switch result {
        case .options(let options):
            models = options.models
            modelSelectionDeclared = options.modelSelectionDeclared
            sampleModeCount = options.modeCount
            successfulReadAt = .now
            settledStatus = .ready
        case .models(let models):
            self.models = models
            modelSelectionDeclared = nil
            sampleModeCount = nil
            successfulReadAt = .now
            settledStatus = .ready
        case .failed(let message, let requiresAuthentication):
            settledStatus = .failed(message)
            authenticationRequired = requiresAuthentication
        }
    }

    func cancelLoad(revision: Int, requestID: UUID) {
        guard pendingRequest?.revision == revision, pendingRequest?.id == requestID else { return }
        pendingRequest = nil
    }

}

enum ModelSettingsScope: CaseIterable {
    case all, favorites, hidden

    var title: LocalizedStringKey {
        switch self {
        case .all: "全部"
        case .favorites: "收藏"
        case .hidden: "已隐藏"
        }
    }
}

struct ModelSettingsCatalogue {
    let all: [RuntimeModel]
    let available: Set<String>
    let favorites: Set<String>
    let hidden: Set<String>
    let defaultModelID: String?

    init(models: [RuntimeModel], preferences: WorkspaceModelPreferences) {
        var seen: Set<String> = []
        all = (models + preferences.savedModelReferences).filter { seen.insert($0.identity).inserted }
        available = Set(models.map(\.identity))
        favorites = Set(preferences.favorites.map(\.identity))
        hidden = preferences.hiddenModelIdentities
        defaultModelID = preferences.defaultModel?.identity
    }

    func rows(in scope: ModelSettingsScope, query: String = "") -> [RuntimeModel] {
        let matches = all.filter { ModelPresentation.matches($0, query: query) }
        switch scope {
        case .all:
            let visible = matches.filter { !hidden.contains($0.identity) }
            return visible.filter { favorites.contains($0.identity) } + visible.filter { !favorites.contains($0.identity) }
        case .favorites:
            return matches.filter { favorites.contains($0.identity) && !hidden.contains($0.identity) }
        case .hidden:
            return matches.filter { hidden.contains($0.identity) }
        }
    }

    func rowStatus(for modelID: String, verified: Bool) -> ModelSettingsRowStatus {
        ModelSettingsRowStatus(favorite: favorites.contains(modelID), isDefault: defaultModelID == modelID,
                               availability: !verified ? .unverified : available.contains(modelID) ? .available : .unavailable)
    }
}

struct ModelSettingsRowStatus {
    enum Availability: Equatable {
        case available, unverified, unavailable

        var title: LocalizedStringKey? {
            switch self {
            case .available: nil
            case .unverified: "无法验证"
            case .unavailable: "当前不可用"
            }
        }
    }

    let favorite: Bool
    let isDefault: Bool
    let availability: Availability
}

struct ACPRuntimeModelSettingsView: View {
    let workspace: WorkspaceController
    let settings: AppSettings
    let runtimeID: String
    var directory: ModelDirectoryState
    let scroll: ScrollViewProxy
    let authenticate: (() -> Void)?
    var resumeAfterLogin = 0

    @State private var refreshRequest: UUID?
    @State private var failureToReveal: ModelDirectoryState.SaveFailure?
    @FocusState private var focus: Focus?

    private enum Focus: Hashable {
        case search, actions(String)
    }

    private struct SaveFailureAnchor: Hashable {
        let runtimeID: String
        let source: ModelDirectoryState.SaveSource
    }

    private var preferences: WorkspaceModelPreferences {
        workspace.modelPreferences(forRuntime: runtimeID)
    }

    private var configurationRevision: Int { settings.acpConfigurationRevision(for: runtimeID) }
    private var loadStatus: ModelDirectoryState.LoadStatus { directory.loadStatus(for: configurationRevision) }
    private var verified: Bool { loadStatus == .ready }
    private var configurationWriteInProgress: Bool { settings.isChangingACPConfiguration(for: runtimeID) }
    private var settingsWriteInProgress: Bool { settings.isWritingACPSettings(for: runtimeID) }
    private var modelEditsDisabled: Bool {
        workspace.isShuttingDown || settingsWriteInProgress
    }

    private var inlineSaveFailure: ModelDirectoryState.SaveFailure? {
        guard let failure = directory.saveFailure, failure == failureToReveal,
              case .model = failure.source else { return nil }
        return failure
    }

    var body: some View {
        let catalogue = ModelSettingsCatalogue(models: directory.models, preferences: preferences)
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            defaultModel(catalogue)
            if let saveFailure = directory.saveFailure, inlineSaveFailure == nil {
                saveFeedback(saveFailure)
            }
            SettingsDivider()
            HStack {
                Text("模型").zivviFont(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if directory.successfulReadAt != nil {
                    Text("\(catalogue.all.count) 个模型").settingsDetailLines()
                }
                Button { refreshRequest = UUID() } label: {
                    IconButtonLabel(systemName: "arrow.clockwise")
                }
                .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                .disabled(loadStatus == .loading || modelEditsDisabled)
                .help("读取模型")
                .accessibilityLabel("读取模型")
            }
            catalogueBody(catalogue)
        }
        .accessibilityIdentifier("model-settings")
        .task(id: refreshRequest) {
            guard let request = refreshRequest, !configurationWriteInProgress else { return }
            await loadModels(request)
            if refreshRequest == request { refreshRequest = nil }
        }
        .onChange(of: configurationRevision) { refreshRequest = nil }
        .onChange(of: resumeAfterLogin) { refreshRequest = UUID() }
        .onChange(of: directory.saveFailure) { _, failure in failureToReveal = failure }
        .task(id: failureToReveal) {
            guard let failure = failureToReveal else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            scroll.scrollTo(SaveFailureAnchor(runtimeID: runtimeID, source: failure.source))
        }
    }

    private func defaultModel(_ catalogue: ModelSettingsCatalogue) -> some View {
        SettingsControlRow {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                Text("默认模型").zivviFont(.body, weight: .medium)
                if let model = preferences.defaultModel,
                   let title = catalogue.rowStatus(for: model.identity, verified: verified).availability.title {
                    Text(title).settingsDetailLines()
                }
            }
        } control: {
            defaultModelMenu(catalogue)
        }
    }

    private enum DefaultModelChoice: Hashable {
        case followAgent, model(String)
    }

    private func defaultModelMenu(_ catalogue: ModelSettingsCatalogue) -> some View {
        let choices = verified ? catalogue.rows(in: .all).filter { catalogue.available.contains($0.identity) } : []
        let repeatedNames = Set(Dictionary(grouping: choices, by: \.name).filter { $0.value.count > 1 }.keys)
        return FlatMenu(width: 340, triggerTreatment: .outlined, restoresTriggerFocus: true) {
            HStack(spacing: 6) {
                if let model = preferences.defaultModel {
                    Text(verbatim: model.name).lineLimit(1).truncationMode(.middle).help(model.modelID)
                } else {
                    Text("跟随智能体默认")
                }
                FlatDisclosureChevron(.down)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        } content: { select in
            let selectedID = preferences.defaultModel?.identity
            let follow = FlatMenuItem(id: DefaultModelChoice.followAgent, title: Text("跟随智能体默认"), selected: selectedID == nil) {
                select { changeDefaultModel(nil, from: .defaultModel) }
            }
            let items = choices.map { model in
                let title = repeatedNames.contains(model.name) ? "\(model.name) · \(model.modelID)" : model.name
                return FlatMenuItem(id: DefaultModelChoice.model(model.identity), title: Text(verbatim: title), selected: selectedID == model.identity) {
                    select { changeDefaultModel(model, from: .defaultModel) }
                }
            }
            FlatMenuItems(items: [follow] + items)
        }
        .disabled(modelEditsDisabled || (preferences.defaultModel == nil && choices.isEmpty))
        .accessibilityLabel("新会话默认模型")
        .accessibilityHint(preferences.defaultModel.map { Text(verbatim: $0.name) } ?? Text("跟随智能体默认"))
        .accessibilityIdentifier("change-default-model")
    }

    private func changeDefaultModel(_ model: RuntimeModel?, from source: ModelDirectoryState.SaveSource,
                                    afterSaving: @escaping @MainActor () -> Void = {}) {
        guard preferences.defaultModel?.identity != model?.identity else { return }
        save(from: source, requiresAvailableModel: model,
             { await workspace.setDefaultModel(model, forRuntime: runtimeID) }, afterSaving: afterSaving)
    }

    private func catalogueBody(_ catalogue: ModelSettingsCatalogue) -> some View {
        @Bindable var directory = directory
        let listed = catalogue.rows(in: directory.scope, query: directory.query)
        let repeatedNames = Set(Dictionary(grouping: catalogue.all, by: \.name).filter { $0.value.count > 1 }.keys)
        return VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            TextField("搜索模型", text: $directory.search)
                .flatInputSurface()
                .focused($focus, equals: .search)
                .accessibilityIdentifier("search-model-settings")
            FlatSegmentedControl(title: "模型范围", values: ModelSettingsScope.allCases, selection: $directory.scope) { scope in
                Text("\(Text(scope.title)) \(catalogue.rows(in: scope).count)")
            }
            if settingsWriteInProgress {
                FlatProgressView("智能体设置正在更新…").controlSize(.small)
            } else {
                catalogueStatus(listed: listed)
                    .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
            }
            if let saveFailure = inlineSaveFailure, case .model(let id) = saveFailure.source,
               !listed.contains(where: { $0.identity == id }) {
                saveFeedback(saveFailure)
            }
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(listed, id: \.identity) { model in
                    VStack(alignment: .leading, spacing: 4) {
                        modelRow(model, visible: !catalogue.hidden.contains(model.identity),
                                 status: catalogue.rowStatus(for: model.identity, verified: verified),
                                 showsID: repeatedNames.contains(model.name))
                        if let saveFailure = inlineSaveFailure, saveFailure.source == .model(model.identity) {
                            saveFeedback(saveFailure)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func catalogueStatus(listed: [RuntimeModel]) -> some View {
        if let readAt = directory.successfulReadAt {
            Text("读取于 \(readAt, format: .dateTime.month().day().hour().minute())").settingsDetailLines()
        }
        switch loadStatus {
        case .unchecked:
            Text("读取模型会启动智能体并创建一次探测会话。").settingsDetailLines()
        case .loading:
            HStack {
                FlatProgressView("正在读取模型…").controlSize(.small)
                Button("取消读取") { refreshRequest = nil }
            }
        case .outdated:
            FeedbackBanner(text: String(localized: "配置已变更，请重新读取模型。"), warning: true)
            Button("重新读取模型") { refreshRequest = UUID() }.disabled(modelEditsDisabled)
        case .failed(let detail):
            FeedbackBanner(text: detail, warning: true)
            if directory.needsAuthentication(for: configurationRevision), let authenticate {
                Button("登录…", action: authenticate)
                    .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
            } else {
                Button("重新读取模型") { refreshRequest = UUID() }.disabled(modelEditsDisabled)
            }
        case .ready:
            if directory.models.isEmpty {
                if directory.modelSelectionDeclared == false {
                    Text("此智能体未提供模型选择。").settingsDetailLines()
                } else {
                    Text("暂时没有可选模型。").settingsDetailLines()
                }
            }
            if listed.isEmpty, !directory.query.isEmpty {
                Text("没有匹配的模型。").settingsDetailLines()
            } else if listed.isEmpty, directory.scope != .all || !directory.models.isEmpty {
                Text("此筛选暂无模型。").settingsDetailLines()
            }
        }
    }

    private func saveFeedback(_ failure: ModelDirectoryState.SaveFailure) -> some View {
        FeedbackBanner(text: failure.message, warning: true)
            .id(SaveFailureAnchor(runtimeID: runtimeID, source: failure.source))
    }

    private func modelRow(_ model: RuntimeModel, visible: Bool, status: ModelSettingsRowStatus, showsID: Bool) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(verbatim: model.name).lineLimit(1).truncationMode(.middle)
                    if status.isDefault {
                        Text("默认模型").zivviFont(.caption, weight: .medium)
                            .foregroundStyle(ZivviTheme.secondaryText)
                            .fixedSize()
                    }
                }
                if showsID { modelIdentifier(model.modelID) }
            }
            .foregroundStyle(visible ? ZivviTheme.primaryText : ZivviTheme.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(model.id)
            .accessibilityElement(children: .combine)

            if let title = status.availability.title {
                Text(title).settingsDetailLines()
            }
            modelQuickActions(model, visible: visible, status: status)
            modelActions(model, visible: visible, status: status)
        }
        .padding(.vertical, 2)
    }

    private func modelQuickActions(_ model: RuntimeModel, visible: Bool, status: ModelSettingsRowStatus) -> some View {
        let available = status.availability == .available
        let favoriteLabel: LocalizedStringKey = status.favorite ? "取消收藏" : "收藏模型"
        let visibilityLabel: LocalizedStringKey = if status.isDefault && visible {
            "请先更换默认模型"
        } else {
            visible ? "隐藏模型" : "恢复模型"
        }
        return HStack(spacing: 2) {
            Button {
                save(from: .model(model.identity), requiresAvailableModel: status.favorite ? nil : model, {
                    await workspace.setFavoriteModel(model, isFavorite: !status.favorite, forRuntime: runtimeID)
                }) { restoreModelFocus(model.identity) }
            } label: {
                LightningIconView(systemName: status.favorite ? "star.fill" : "star", size: 13)
            }
            .buttonStyle(FlatControlButtonStyle())
            .disabled(!available && !status.favorite)
            .help(favoriteLabel)
            .accessibilityLabel(Text("\(Text(favoriteLabel)) · \(model.name)"))
            .accessibilityAddTraits(status.favorite ? .isSelected : [])
            Button {
                save(from: .model(model.identity), requiresAvailableModel: visible ? model : nil, {
                    await workspace.setModelVisible(model, isVisible: !visible, forRuntime: runtimeID)
                }) { restoreModelFocus(model.identity) }
            } label: {
                IconButtonLabel(systemName: visible ? "eye" : "eye.slash")
            }
            .buttonStyle(FlatControlButtonStyle())
            .disabled(visible && (!available || status.isDefault))
            .help(visibilityLabel)
            .accessibilityLabel(Text("\(Text(visibilityLabel)) · \(model.name)"))
        }
        .disabled(modelEditsDisabled)
    }

    private func modelActions(_ model: RuntimeModel, visible: Bool, status: ModelSettingsRowStatus) -> some View {
        let title = Text("模型操作：\(model.name)")
        return FlatMenu(width: 190, onDismiss: {
            if focus == nil { restoreModelFocus(model.identity) }
        }) {
            IconButtonLabel(systemName: "ellipsis")
        } content: { select in
            let available = status.availability == .available
            FlatMenuItems(items: [
                FlatMenuItem(id: "default", title: Text("设为默认"), enabled: available && visible && !status.isDefault) {
                    select { changeDefaultModel(model, from: .model(model.identity)) { restoreModelFocus(model.identity) } }
                },
                FlatMenuItem(id: "copy-id", title: Text("复制模型 ID"), dividerBefore: true) {
                    select { copyModelID(model.id) }
                }
            ])
        }
        .fixedSize()
        .disabled(modelEditsDisabled)
        .focused($focus, equals: .actions(model.identity))
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("model-actions-\(model.identity)")
    }

    private func modelIdentifier(_ id: String) -> some View {
        Text(verbatim: id).lineLimit(1).truncationMode(.middle)
            .zivviFont(.caption, design: .monospaced)
            .foregroundStyle(ZivviTheme.secondaryText)
    }

    private func copyModelID(_ id: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(id, forType: .string)
    }

    private func restoreModelFocus(_ id: String) {
        guard focus == nil || focus == .actions(id) else { return }
        let catalogue = ModelSettingsCatalogue(models: directory.models, preferences: preferences)
        focus = catalogue.rows(in: directory.scope, query: directory.query).contains(where: { $0.identity == id })
            ? .actions(id) : .search
    }

    private func save(from source: ModelDirectoryState.SaveSource, requiresAvailableModel model: RuntimeModel?,
                      _ operation: @escaping @MainActor () async -> Bool,
                      afterSaving: @escaping @MainActor () -> Void = {}) {
        guard !workspace.isShuttingDown, settings.beginACPModelPreferencesWrite(for: runtimeID) else { return }
        directory.saveFailure = nil
        Task {
            defer { settings.endACPModelPreferencesWrite(for: runtimeID) }
            if let model, !verified || !directory.models.contains(where: { $0.identity == model.identity }) {
                directory.saveFailure = .init(source: source, message: String(localized: "模型目录尚未确认，请重新读取后重试。"))
                return
            }
            let saved = await operation()
            if saved {
                await Task.yield()
                afterSaving()
            } else {
                let message = workspace.storageError ?? String(localized: "无法保存模型设置，请重试。")
                directory.saveFailure = .init(source: source, message: message)
            }
        }
    }

    private func loadModels(_ request: UUID) async {
        let revision = configurationRevision
        directory.beginLoad(revision: revision, requestID: request)
        let result: ModelDirectoryState.LoadResult
        var cleanupUnconfirmed = false
        do {
            result = .options(try await workspace.configurationOptions(forRuntime: runtimeID))
        } catch {
            let failure = error as? RuntimeFailure
            cleanupUnconfirmed = failure?.kind == .supervision
            let message = failure?.detail ?? String(localized: "模型目录读取失败，请检查连接设置。")
            result = .failed(message, authenticationRequired: failure?.kind == .authentication)
        }
        guard !Task.isCancelled || cleanupUnconfirmed else {
            directory.cancelLoad(revision: revision, requestID: request)
            return
        }
        directory.finishLoad(result, requested: revision, current: configurationRevision, requestID: request)
    }
}
