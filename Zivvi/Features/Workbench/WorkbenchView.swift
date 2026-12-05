import SwiftUI
import AppKit
import AgentRuntimeCore
import OrchestrationCore

private extension SessionPresentation {
    func containsTranscriptItem(_ item: TranscriptItem) -> Bool {
        controller.transcript.contains { $0 === item } || frozenTranscript.contains { $0 === item }
    }

    var transcriptItemValidator: ToolResultSource.Validator {
        { [weak self] item in self?.containsTranscriptItem(item) == true }
    }
}

enum SessionManagementAction {
    case archive, deleteDraft, deleteRemoteHistory, forceEnd, confirmRetirement
}

extension ACPPoolStatus {
    var label: LocalizedStringKey {
        switch self {
        case .starting: "正在启动"
        case .ready: "已连接"
        case .reconnecting: "正在重连"
        case .dedicated: "按会话启动"
        case .needsLogin: "需要登录"
        case .failed: "连接失败"
        }
    }
}

struct WorkbenchView: View {
    private static let minimumSidebarWidth: CGFloat = 220

    let workspace: WorkspaceController
    let settings: AppSettings
    let projectFiles: ProjectFilesControls
    let quitRequest: Int
    let openSettingsRequest: Int
    let terminate: (_ restarting: Bool, _ onCancel: @escaping () -> Void) -> Void
    @Binding var sidebarVisibility: NavigationSplitViewVisibility
    var canAutomaticallyPresentInteraction: (() -> Bool)? = nil
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var modal: WorkbenchModal?
    @State private var providerConnectionRequest: ProviderConnectionRequest?
    @State private var lastArchivedSessionID: UUID?
    @State private var sessionManagementError: String?
    @State private var remoteHistoryDeletionID: UUID?
    @State private var lastPresentedInteractionID: String?
    @State private var preparingToQuit = false
    @State private var sidebarFilter = SessionSidebarFilter()
    @State private var actionAfterSheet: (() -> Void)?
    @State private var isOpeningProjectOrCreatingSession = false
    @State private var workspaceHomeCreationFailed = false
    @State private var newSessionFocus: (id: UUID, canFocus: () -> Bool)?
    @State private var sidebarSearchFocusRequested = false
    @State private var gitStore: GitStatusStore
    @State private var navigatorModel: ProjectNavigatorModel
    @State private var dashboard = TaskDashboardModel()
    @State private var guidanceSelections: [HistorySegment: WorkContext] = [:]
    @State private var readableGuidanceHistory: HistorySegment?
    @State private var guidanceTap: String?
    @State private var planSummary: (key: String, excerpt: String)?
    @State private var planReadGeneration = 0
    private struct PlanRead: Equatable {
        let entry: GuidanceEntry?
        let generation: Int
    }
    @State private var pendingGuidanceNavigation: GuidanceEntry?
    @State private var handoffRoute: GuidanceHandoffRoute?
    @State private var guidanceFeedback: (token: UUID, segment: HistorySegment, text: String, failed: Bool)?
    @State private var tabsModel: WorkbenchTabsModel

    @State private var readingPositions: WindowTranscriptPositions
    @State private var detailWidth: CGFloat = 0
    @State private var workbenchSize: CGSize = .zero
    @State private var preferredEditorWidth: CGFloat? = nil
    @State private var editorDragWidth: CGFloat?
    @State private var isHoveringEditorDivider = false
    @State private var imagePreview: ImagePreviewSelection?

    init(workspace: WorkspaceController, settings: AppSettings, quitRequest: Int, openSettingsRequest: Int,
         terminate: @escaping (_ restarting: Bool, _ onCancel: @escaping () -> Void) -> Void,
         sidebarVisibility: Binding<NavigationSplitViewVisibility>,
         projectFiles: ProjectFilesControls = ProjectFilesControls(),
         readingPositions: WindowTranscriptPositions = WindowTranscriptPositions(),
         gitStore: GitStatusStore? = nil,
         navigatorModel: ProjectNavigatorModel? = nil,
         tabsModel: WorkbenchTabsModel? = nil,
         canAutomaticallyPresentInteraction: (() -> Bool)? = nil,
         initialImagePreview: ImagePreviewSelection? = nil) {
        _readingPositions = State(initialValue: readingPositions)
        _gitStore = State(initialValue: gitStore ?? GitStatusStore())
        _navigatorModel = State(initialValue: navigatorModel ?? ProjectNavigatorModel())
        _tabsModel = State(initialValue: tabsModel ?? WorkbenchTabsModel())
        self.projectFiles = projectFiles
        self.workspace = workspace
        self.settings = settings
        self.quitRequest = quitRequest
        self.openSettingsRequest = openSettingsRequest
        self.terminate = terminate
        _sidebarVisibility = sidebarVisibility
        self.canAutomaticallyPresentInteraction = canAutomaticallyPresentInteraction
        _imagePreview = State(initialValue: initialImagePreview)
    }

    var body: some View {
        observedWindowContent
            .sheet(item: $modal, onDismiss: sheetDidDismiss, content: presentedModal)
            .scrollIndicators(.never)
    }

    private var observedWindowContent: some View {
        windowWithEditorObservers
            .task(id: guidanceOwnership) { await restoreGuidance() }
            .onChange(of: tabsModel.navigationRevision) {
                guard let entry = pendingGuidanceNavigation else { return }
                if entry.item.action == .handoff {
                    if handoffRoute?.matches(entry, destination: tabsModel.activeDestination, navigation: tabsModel.navigationRevision) != true {
                        settleGuidanceNavigation(entry, success: false)
                    }
                } else if tabsModel.activeDestination != .tasks { settleGuidanceNavigation(entry, success: false) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .workPlanSourcesDidChange).receive(on: RunLoop.main)) { note in
                guard let changed = note.object as? Set<HistoryMessageReference>,
                      let entry = visiblePlan, case let .create(source, _, _, _) = entry.item.action,
                      changed.contains(source) else { return }
                planSummary = nil
                planReadGeneration &+= 1
            }
            .task(id: PlanRead(entry: visiblePlan, generation: planReadGeneration)) {
                planSummary = nil
                guard let entry = visiblePlan, case let .create(_, hash, _, _) = entry.item.action,
                      let reader = workspace.history,
                      let text = try? await settings.semanticGuidance.planText(for: entry, reader: reader),
                      let summary = GuidancePresentation.planExcerpt(text, matching: hash),
                      !Task.isCancelled, visiblePlan == entry else { return }
                planSummary = (entry.item.key, summary)
            }
            .task(id: guidanceHistoryTarget) {
                let segment = guidanceHistoryTarget
                readableGuidanceHistory = nil
                guard let segment, let history = workspace.history else { return }
                let readable = await hasGuidanceHistory(segment, reader: history)
                if !Task.isCancelled, guidanceHistoryTarget == segment, readable {
                    readableGuidanceHistory = segment
                }
            }
            .task(id: workspace.state.projects) {
                await dashboard.watch(projects: workspace.state.projects, domain: workspace.tasks)
            }
            .onChange(of: tabsModel.browsingSavedWork, initial: true) { _, browsing in
                workspace.isTaskPageVisible = browsing
            }
            .onChange(of: workspace.newSessionRequest) { _, _ in requestNewSession() }
            .onChange(of: workspace.openProjectRequest) { _, _ in openProject() }
            .onChange(of: openSettingsRequest) { _, _ in presentSettings(.general) }
            .onChange(of: settings.preferences) { _, value in workspace.setPreferences(value) }
            .onChange(of: quitRequest) { _, _ in prepareToQuit(restarting: false) }
            .onChange(of: shouldKeepPresentedInteraction) { _, keepPresented in
                if !keepPresented, case .interaction = modal { modal = nil }
            }
            .onChange(of: modal != nil) { _, hasModal in
                if hasModal { imagePreview = nil }
            }
            .onChange(of: preparingToQuit) { _, quitting in
                if quitting { imagePreview = nil }
            }
            .onChange(of: workspace.viewed?.id) { _, _ in
                imagePreview = nil
                tabsModel.invalidateFileOpenRequests()
            }
            .onChange(of: imagePreview?.isCurrent) { _, current in
                if current == false { imagePreview = nil }
            }
    }

    private var windowWithEditorObservers: some View {
        windowWithSystemObservers
            .onChange(of: workspace.completedTurnsByDirectory) { previous, current in
                for (path, turns) in current where previous[path] != turns {
                    gitStore.refresh(directory: path, force: true)
                    tabsModel.checkExternalChanges(in: path)
                }
            }
            .onChange(of: workspace.state.selectedSessionID, initial: true) { _, id in
                if let newSessionFocus, newSessionFocus.id != id { self.newSessionFocus = nil }
                tabsModel.syncActiveConversation(id)
                if let id, let path = workspace.workingDirectory(for: id) {
                    gitStore.refresh(directory: path)
                }
            }
            .onChange(of: workspace.state.sessions.map(\.id)) { _, _ in
                let activeIDs = Set(workspace.state.sessions.filter { $0.archivedAt == nil }.map(\.id))
                tabsModel.pruneConversations(validIDs: activeIDs.union(tabsModel.historyLocations.keys))
            }
            .onChange(of: showsWorkspaceHome) { _, showsHome in
                if !showsHome { workspaceHomeCreationFailed = false }
            }
            .onChange(of: projectFiles.isOpen) { _, open in
                syncProjectFilesOpenState(open)
            }
            .onChange(of: tabsModel.isEditorVisible) { _, visible in
                syncEditorVisibleState(visible)
            }
            .onChange(of: showsEditorArea) { _, visible in
                if !visible { tabsModel.invalidateFileOpenRequests() }
            }
            .onChange(of: filesAreBlocked) { _, blocked in
                if blocked { tabsModel.invalidateFileOpenRequests() }
            }
            .onDisappear { tabsModel.invalidateFileOpenRequests() }
    }

    private var windowWithSystemObservers: some View {
        windowContent
            .onGeometryChange(for: CGSize.self, of: \.size) { workbenchSize = $0 }
            .task(id: workspace.initialized) { await workspace.refreshWorkspaceHistory() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                handleApplicationDidBecomeActive()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in
                Task { @MainActor in presentCurrentInteractionIfPossible() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                Task { @MainActor in presentCurrentInteractionIfPossible() }
            }
            .onChange(of: automaticInteraction?.id, initial: true) { _, _ in
                presentCurrentInteractionIfPossible()
            }
            .onChange(of: appearsActive) { _, active in
                if active { presentCurrentInteractionIfPossible() }
            }
    }

    private func handleApplicationDidBecomeActive() {
        if let id = workspace.selected?.id, let path = workspace.workingDirectory(for: id) {
            gitStore.refresh(directory: path, force: true)
        }
        for project in workspace.state.projects where navigatorModel.mode(for: project.id) != .sessions {
            gitStore.refresh(directory: project.path)
        }
        tabsModel.checkExternalChanges()
        Task { await settings.notifications.refreshAuthorization() }
        Task { await workspace.refreshWorkspaceHistory() }
        presentCurrentInteractionIfPossible()
    }

    private func syncProjectFilesOpenState(_ open: Bool) {
        guard open != tabsModel.isEditorVisible else { return }
        if open {
            if let first = tabsModel.editorTabs.first, tabsModel.activeEditorTabID == nil {
                tabsModel.activateEditorTab(first.id)
            } else {
                tabsModel.isEditorVisible = true
            }
        } else {
            tabsModel.isEditorVisible = false
        }
    }

    private func syncEditorVisibleState(_ visible: Bool) {
        if visible && !projectFiles.isOpen { projectFiles.open() }
        else if !visible && projectFiles.isOpen { projectFiles.close() }
        if visible && shouldCollapseSidebarForEditor {
            sidebarVisibility = .detailOnly
        }
    }

    private func presentedModal(_ value: WorkbenchModal) -> some View {
        Group {
            switch value {
            case .interaction(let request, let controller, let title, let projectDirectory):
                let childTitle = request.subagentID.map { id in
                    controller.liveSubagentTitle(id) ?? id
                }
                InteractionView(request: request, controller: controller, sessionTitle: childTitle ?? title, availableSize: workbenchSize,
                                projectDirectory: projectDirectory)
                    .id(request.id)
            case .toolFailures(let failures):
                ToolFailureDetailsSheet(failures: failures, close: { modal = nil })
            case .taskPlan(let controller):
                TaskPlanDetailsSheet(controller: controller,
                                     canOpenFile: { !filesAreBlocked && projectLocation(for: $0) != nil },
                                     openFile: { openTranscriptFile($0, projectOnly: true) },
                                     close: { modal = nil })
            case .chooseSessionProject(let fromWorkspaceHome):
                projectSelectionSheet(fromWorkspaceHome: fromWorkspaceHome)
            case .importACPHistory(let projectID, let directory):
                ACPHistoryImportView(workspace: workspace, settings: settings, projectID: projectID, directory: directory) {
                    if let id = workspace.selected?.id { tabsModel.openConversation(id) }
                    sidebarFilter.reveal(in: projectID)
                } openAgentSettings: { agentID in
                    actionAfterSheet = { presentConnectionSettings(for: agentID) }
                    modal = nil
                }
            case .confirmation(let request):
                FlatConfirmation(request: request, cancel: { modal = nil }) { action in
                    actionAfterSheet = action
                    modal = nil
                }
            case .deleteACPHistory(let id, let target, let revision, let title):
                ACPRemoteHistoryDeletionSheet(title: title) { interaction in
                    guard !preparingToQuit, remoteHistoryDeletionID == nil, modal?.id == id.uuidString else {
                        throw CancellationError()
                    }
                    remoteHistoryDeletionID = id
                    try await settings.withACPHistoryControl(agentID: target.agentID,
                                                             directory: URL(fileURLWithPath: target.directory),
                                                             revision: revision) { control in
                        try await interaction.run(on: control) {
                            try await workspace.deleteRemoteHistory(target, sharedConnectionID: await control.sharedConnectionID) { remoteID in
                                try Task.checkCancellation()
                                interaction.beginRemoteRequest()
                                try await control.delete(sessionID: remoteID)
                            }
                        }
                    }
                } didFinish: { error in
                    guard remoteHistoryDeletionID == id else { return }
                    remoteHistoryDeletionID = nil
                    if let error { sessionManagementError = error }
                    if case .deleteACPHistory(let presentedID, _, _, _) = modal, presentedID == id { modal = nil }
                }
            case .settings(let section, let preferredProjectID):
                SettingsPanel(workspace: workspace, settings: settings, initialSection: section,
                              preferredProjectID: preferredProjectID ?? sidebarFilter.projectID ?? workspace.selectedProject?.id,
                              availableSize: workbenchSize, providerConnectionRequest: $providerConnectionRequest,
                              projectDeleted: { id in
                                  if sidebarFilter.projectID == id { sidebarFilter.projectID = nil }
                              },
                              openArchivedSession: openArchivedSession,
                              close: { modal = nil }, restart: { prepareToQuit(restarting: true) })
                    .presentationSizing(.fitted)
            }
        }
        .flatPanelContent()
        .zivviTypography(settings.interfaceFontSize)
        .presentationBackground(ZivviTheme.pageBackground)
    }

    private var windowContent: some View {
        ZStack {
            VStack(spacing: 0) {
                NavigationSplitView(columnVisibility: $sidebarVisibility) {
                    workbenchSidebar
                } detail: {
                    workbenchDetail
                }
                .overlay {
                    SidebarDividerHighlight(isEnabled: sidebarVisibility != .detailOnly && !filesAreBlocked)
                }

                GlobalStatusBar(
                    workspace: workspace,
                    toolSearchPaths: settings.acpAgents.filter(\.enabled).flatMap(\.toolSearchPaths),
                    showsAntigravityQuota: settings.showsAntigravityQuota,
                    openSettings: { presentSettings(.general) },
                    toggleDashboard: { tabsModel.toggleStatistics(in: workspace) },
                    openTasks: { tabsModel.openTasks() },
                    showingTasks: tabsModel.activeDestination == .tasks
                )
            }
            .allowsHitTesting(imagePreview == nil)
            .accessibilityHidden(imagePreview != nil)
            .background {
                WorkbenchTitlebar(
                    sidebarVisibility: $sidebarVisibility,
                    workspace: workspace,
                    tabsModel: tabsModel,
                    gitStore: gitStore,
                    detailWidth: detailWidth,
                    showsEditorArea: showsEditorArea,
                    editorWidth: resolvedEditorWidth,
                    isLightboxPresented: imagePreview != nil,
                    onSelectSession: { id in
                        if let history = tabsModel.historyLocations[id] { tabsModel.openHistory(history, restore: true) }
                        else { selectSessionInTabs(id) }
                    },
                    onCloseSession: { closeConversationTab($0) },
                    onNewSession: { requestNewSession() },
                    onManageSession: requestSessionManagement,
                    onJumpToGit: { jumpProjectToGit($0) },
                    onToggleEditor: { toggleEditorArea() },
                    onRequestCloseEditorTab: { requestCloseEditorTab($0) },
                    onCollapseEditor: { tabsModel.isEditorVisible = false }
                )
                .frame(width: 0, height: 0)
            }

            if let imagePreview, imagePreview.isCurrent {
                AttachmentImagePreview(selection: imagePreview) {
                    self.imagePreview = nil
                }
                .zIndex(10)
            }
        }
        .background(ZivviTheme.pageBackground.ignoresSafeArea())
        .onChange(of: filesAreBlocked, initial: true) { _, blocked in
            projectFiles.blocked = blocked
        }
    }

    private var activeEditorFile: (projectID: UUID, path: ProjectFilePath)? {
        guard tabsModel.isEditorVisible,
              let kind = tabsModel.activeEditorTab?.kind,
              case .file(let projectID, _, _, let path, _) = kind else { return nil }
        return (projectID, path)
    }

    private var activeEditorDiff: (projectID: UUID, path: String, scope: GitDiffScope)? {
        guard tabsModel.isEditorVisible,
              let kind = tabsModel.activeEditorTab?.kind,
              case .gitDiff(let projectID, _, _, let path, _, let scope, _) = kind else { return nil }
        return (projectID, path, scope)
    }

    private var activeEditorCommit: (projectID: UUID, hash: String)? {
        guard tabsModel.isEditorVisible,
              let kind = tabsModel.activeEditorTab?.kind,
              case .commit(let projectID, _, _, let hash, _, _) = kind else { return nil }
        return (projectID, hash)
    }

    private var workbenchSidebar: some View {
        SessionSidebar(
            workspace: workspace,
            filter: $sidebarFilter,
            searchFocusRequested: $sidebarSearchFocusRequested,
            navigator: navigatorModel,
            gitStore: gitStore,
            openProject: openProject,
            createSessionInProject: { createSession(in: $0) },
            onSelectSession: { selectSessionInTabs($0) },
            onOpenFile: { project, entry in openEditorFile(project: project, entry: entry) },
            onOpenDiff: { project, change, checkoutRoot in
                openEditorDiff(project: project, change: change, checkoutRoot: checkoutRoot)
            },
            onOpenCommit: { project, commit in openEditorCommit(project: project, commit: commit) },
            manageSession: requestSessionManagement,
            activeEditorFile: activeEditorFile,
            activeEditorDiff: activeEditorDiff,
            activeEditorCommit: activeEditorCommit,
            showsImportHistory: settings.acpAgents.contains(where: { $0.enabled }),
            importHistory: { requestACPHistory() }
        )
        .frame(minWidth: Self.minimumSidebarWidth)
        .navigationSplitViewColumnWidth(min: Self.minimumSidebarWidth, ideal: 260, max: 380)
        .toolbar(removing: .sidebarToggle)
    }

    private static let minimumConversationWidth: CGFloat = 420
    private static let minimumEditorWidth: CGFloat = 360
    private static let minimumWindowWidthWithSidebarAndEditor: CGFloat = 1000
    private static let minimumDetailWidthWithEditor =
        minimumConversationWidth + minimumEditorWidth + ResizeDividerStyle.restingWidth

    private var shouldCollapseSidebarForEditor: Bool {
        workbenchSize.width > 0 && workbenchSize.width < Self.minimumWindowWidthWithSidebarAndEditor &&
            sidebarVisibility != .detailOnly
    }

    private var canFitEditorArea: Bool {
        detailWidth == 0 || detailWidth >= Self.minimumDetailWidthWithEditor
    }

    private var showsEditorArea: Bool {
        tabsModel.isEditorVisible && canFitEditorArea
    }

    private var resolvedEditorWidth: CGFloat {
        guard detailWidth > 0 else { return 480 }
        let target = preferredEditorWidth ?? floor(detailWidth * 0.45)
        return min(maximumEditorWidth, max(Self.minimumEditorWidth, target))
    }

    private var maximumEditorWidth: CGFloat {
        max(Self.minimumEditorWidth, detailWidth - Self.minimumConversationWidth - ResizeDividerStyle.restingWidth)
    }

    private var filesAreBlocked: Bool {
        modal != nil || preparingToQuit || actionAfterSheet != nil || imagePreview != nil
    }

    private var workbenchDetail: some View {
        VStack(spacing: 0) {
            ZivviDivider(color: ZivviTheme.subtleDivider)
            HStack(spacing: 0) {
                sessionColumn(excludedTrailingWidth: 0)
                    .frame(minWidth: Self.minimumConversationWidth, maxWidth: .infinity, maxHeight: .infinity)

                if showsEditorArea {
                    editorDivider
                    WorkbenchEditorArea(
                        tabsModel: tabsModel,
                        fileOpen: settings.fileOpen,
                        gitStore: gitStore,
                        canOpenExternally: { showsEditorArea && !filesAreBlocked }
                    )
                    .frame(width: resolvedEditorWidth)
                    .frame(maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ZivviTheme.pageBackground)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { detailWidth = $0 }
        .onChange(of: detailWidth) { _, width in
            // Give active editor content priority when the detail columns do not fit.
            if tabsModel.isEditorVisible && tabsModel.activeEditorTab != nil &&
                width > 0 && width < Self.minimumDetailWidthWithEditor,
               sidebarVisibility != .detailOnly {
                sidebarVisibility = .detailOnly
            }
        }
    }

    private var editorDivider: some View {
        let maxEditor = maximumEditorWidth
        let canResize = maxEditor > Self.minimumEditorWidth + 2
        let isDragging = editorDragWidth != nil
        let isHighlighted = canResize && (isHoveringEditorDivider || isDragging)
        let currentWidth = resolvedEditorWidth

        return ZStack {
            ZivviDivider(axis: .vertical, color: ZivviTheme.subtleDivider)
            Rectangle()
                .fill(ResizeDividerStyle.color(hovering: isHighlighted, dragging: isDragging))
                .frame(width: isHighlighted ? ResizeDividerStyle.activeWidth : 0)
        }
        .frame(width: ResizeDividerStyle.restingWidth)
        .overlay {
            Color.clear
                .frame(width: ResizeDividerStyle.hitWidth)
                .contentShape(Rectangle())
                .allowsHitTesting(canResize)
                .onHover { hovering in
                    isHoveringEditorDivider = hovering && canResize
                }
                .pointerStyle(editorDividerPointerStyle(width: currentWidth, maxWidth: maxEditor,
                                                        canResize: canResize, isDragging: isDragging))
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { change in
                            let initial = editorDragWidth ?? currentWidth
                            editorDragWidth = initial
                            preferredEditorWidth = min(maxEditor, max(Self.minimumEditorWidth, initial - change.translation.width))
                        }
                        .onEnded { _ in editorDragWidth = nil }
                )
        }
        .animation(reduceMotion ? nil : .easeOut(duration: ResizeDividerStyle.animationDuration), value: isHighlighted)
        .accessibilityHidden(!canResize)
        .accessibilityLabel("调整编辑区宽度")
        .accessibilityValue(Text(verbatim: String(Int(currentWidth))))
        .accessibilityAdjustableAction { direction in
            let change: CGFloat = direction == .increment ? 24 : -24
            preferredEditorWidth = min(maxEditor, max(Self.minimumEditorWidth, currentWidth + change))
        }
    }

    private func editorDividerPointerStyle(width: CGFloat, maxWidth: CGFloat,
                                           canResize: Bool, isDragging: Bool) -> PointerStyle {
        guard canResize else { return .default }
        if isDragging { return .columnResize }
        var directions: HorizontalDirection.Set = []
        if width < maxWidth - 0.5 { directions.insert(.leading) }
        if width > Self.minimumEditorWidth + 0.5 { directions.insert(.trailing) }
        return directions.isEmpty ? .default : .columnResize(directions: directions)
    }

    private func selectSessionInTabs(_ id: UUID) {
        tabsModel.reveal(id, in: workspace, acknowledge: true)
    }

    private func closeConversationTab(_ id: UUID) {
        let wasHistory = tabsModel.historyLocations[id] != nil
        let wasActive = tabsModel.activeConversationID == id
        let next = tabsModel.closeConversation(id)
        guard wasActive || workspace.state.selectedSessionID == id else { return }
        if tabsModel.browsingSavedWork { return }
        if let next {
            Task {
                guard tabsModel.activeConversationID == next, !tabsModel.browsingSavedWork else { return }
                await workspace.select(next)
            }
        } else if !wasHistory {
            workspace.clearSelection(for: id)
        } else if let selected = workspace.selected {
            tabsModel.openConversation(selected.id)
        }
    }

    private func openEditorFile(project: ProjectRecord, entry: ProjectFileEntry) {
        if shouldCollapseSidebarForEditor {
            sidebarVisibility = .detailOnly
        }
        tabsModel.openFile(project: project, entry: entry)
    }

    private func openEditorDiff(project: ProjectRecord, change: GitFileChange, checkoutRoot: String) {
        if shouldCollapseSidebarForEditor {
            sidebarVisibility = .detailOnly
        }
        tabsModel.openGitDiff(project: project, change: change, checkoutRoot: checkoutRoot)
    }

    private func openEditorCommit(project: ProjectRecord, commit: GitCommitSummary) {
        if shouldCollapseSidebarForEditor {
            sidebarVisibility = .detailOnly
        }
        tabsModel.openCommit(project: project, commit: commit)
    }

    private func openToolDiffInEditor(_ item: TranscriptItem, filePath: String?) {
        guard let sessionID = workspace.viewed?.id else { return }
        let projectName = workspace.selectedProject?.displayName
        tabsModel.openToolDiff(item, sessionID: sessionID, projectName: projectName,
                               title: String(localized: "历史工具变更"), filePath: filePath) { [weak workspace] in
            workspace?.transcriptToolSummary(for: item, in: sessionID)
        }
    }

    private func requestCloseEditorTab(_ tab: WorkbenchTabsModel.EditorTab) {
        guard !tab.isSaving, !tabsModel.isPreparingToTerminate else { return }
        guard tab.isDirty else {
            tabsModel.forceCloseEditorTab(tab.id)
            return
        }
        let name = tabsModel.displayTitle(for: tab)
        presentConfirmation(ConfirmationRequest(
            title: "保存对「\(name)」的更改？",
            message: "关闭前可以选择保存更改或直接放弃未保存的编辑。",
            confirmTitle: "保存并关闭",
            destructive: false,
            cancelTitle: "取消",
            defaultsToCancel: false,
            alternative: .init(title: "放弃更改", treatment: .outlined) {
                tabsModel.forceCloseEditorTab(tab.id)
            }
        ) {
            Task {
                if await tabsModel.saveTab(tab) {
                    if let root = tab.kind.rootPath {
                        gitStore.refresh(directory: root, force: true)
                    }
                    if !tab.isDirty { tabsModel.forceCloseEditorTab(tab.id) }
                }
            }
        })
    }

    private func jumpProjectToGit(_ project: ProjectRecord) {
        sidebarVisibility = .all
        navigatorModel.setMode(.git, for: project, gitStore: gitStore)
    }

    private func toggleEditorArea() {
        if !tabsModel.isEditorVisible && shouldCollapseSidebarForEditor {
            sidebarVisibility = .detailOnly
        }
        tabsModel.toggleEditorArea()
    }

    private func sessionColumn(excludedTrailingWidth: CGFloat) -> some View {
        VStack(spacing: 0) {
            backgroundRuns
            conversationContent(excludedTrailingWidth: excludedTrailingWidth)
            if let message = workspace.storageError {
                HStack {
                    LightningIconView(.exclamationmarkCircle, size: 14)
                    Text(message)
                    if workspace.initialized { Button("重试保存") { Task { _ = await workspace.flush() } } }
                }
                .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                .zivviFont(.caption).padding(12)
                .flatSurface(ZivviTheme.mutedSurface, radius: 10)
            }
            if let error = workspace.error {
                FeedbackBanner(text: error, warning: true)
            }
            if showsWorkspaceHome && workspaceHomeCreationFailed {
                FeedbackBanner(text: String(localized: "无法新建会话。请重试。"), warning: true)
            }
            if let notice = workspace.notice { FeedbackBanner(text: notice, warning: false) }
            if let sessionManagementError { FeedbackBanner(text: sessionManagementError, warning: true) }
            if let id = lastArchivedSessionID, workspace.state.sessions.contains(where: { $0.id == id && $0.archivedAt != nil }) {
                SessionArchivedBanner(undoDisabled: workspace.isOperating(on: id) || workspace.storageError != nil,
                                      undo: { undoArchive(id) }, dismiss: { lastArchivedSessionID = nil })
            }
        }
    }

    private var showsWorkspaceHome: Bool {
        !tabsModel.browsingSavedWork && workspace.initialized && workspace.storageError == nil &&
            workspace.state.selectedSessionID == nil && workspace.viewed == nil &&
            !(showsEditorArea && tabsModel.activeEditorTab != nil)
    }

    private var hasSearchableSessions: Bool {
        let projectIDs = Set(workspace.state.projects.map(\.id))
        return workspace.state.sessions.contains { $0.archivedAt == nil && projectIDs.contains($0.projectID) }
    }

    private func conversationContent(excludedTrailingWidth: CGFloat) -> some View {
        let showsHome = showsWorkspaceHome
        return ZStack {
            if tabsModel.activeDestination == .tasks {
                VStack(spacing: 0) {
                    TaskDashboardView(workspace: workspace, model: dashboard, revealContinuation: { id in
                        if tabsModel.activeDestination == .tasks { tabsModel.reveal(id, in: workspace) }
                    }) { item in
                        guard !item.unavailable, let session = workspace.state.sessions.first(where: {
                            $0.projectID == item.context.projectID && $0.id == item.anchor.sessionID
                        }) else { return }
                        tabsModel.openHistory(WorkHistoryLocation(projectID: item.context.projectID, anchor: item.anchor, origin: item.context).pinRoot(in: session))
                    }
                    .task(id: pendingGuidanceNavigation?.operationID) {
                        if let entry = pendingGuidanceNavigation, [.review, .choosePhase].contains(entry.item.action) {
                            await verifyGuidanceNavigation(entry, forDashboard: true)
                        }
                    }
                    TaskGrantBar(workspace: workspace, settings: settings, task: dashboard.selectedTask)
                }
            } else if let location = tabsModel.activeHistory {
                historyView(location).id(tabsModel.navigationRevision)
            } else if let viewed = workspace.viewed {
                SessionDetail(workspace: workspace, settings: settings, presentation: viewed,
                              taskNotices: taskNotices(for: viewed),
                              guidedHandoff: handoffRoute,
                              handoffPresentation: { route, shown in
                                  guard let entry = pendingGuidanceNavigation, handoffRoute == route,
                                        route.operation == entry.operationID else { return }
                                  if shown { await verifyGuidanceNavigation(entry, forDashboard: false) }
                                  else { settleGuidanceNavigation(entry, success: false) }
                              },
                              openSavedChild: { child in
                                  guard let session = workspace.state.sessions.first(where: { $0.id == viewed.id }),
                                        session.historySegments.contains(child.segment) else { return }
                                  tabsModel.openHistory(.init(projectID: session.projectID, anchor: .child(child.segment, child.id)))
                              },
                              windowScrollState: readingPositions.state(for: viewed.id),
                              blocksComposerPanels: modal != nil || actionAfterSheet != nil || preparingToQuit || imagePreview != nil,
                              excludedTrailingWidth: excludedTrailingWidth,
                              openConnectionSettings: presentConnectionSettings, presentConfirmation: presentConfirmation,
                              presentToolFailures: presentToolFailures,
                              presentTaskPlan: presentTaskPlan,
                              presentInteraction: { presentInteraction(for: viewed.id) },
                              onOpenFile: openTranscriptFile,
                              onOpenToolDiff: openToolDiffInEditor,
                              onOpenHandoffFile: { await openHandoffFile($0, from: $1, for: viewed.id) },
                              onPreviewImage: presentImagePreview)
                    .id(viewed.id)
                    .task(id: newSessionFocus?.id) {
                        guard let focus = newSessionFocus, focus.id == viewed.id else { return }
                        newSessionFocus = nil
                        if workbenchCanPresentInteraction, focus.canFocus(), !filesAreBlocked,
                           workspace.viewed?.id == viewed.id, workspace.storageError == nil,
                           !viewed.loading, viewed.loadError == nil {
                            workspace.focusInput()
                        }
                    }
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            } else if showsHome {
                WorkspaceHomeView(hasProjects: !workspace.state.projects.isEmpty,
                                  hasSearchableSessions: hasSearchableSessions,
                                  projectActionsEnabled: canOpenProjectOrCreateSession,
                                  newSession: { requestNewSession(fromWorkspaceHome: true) },
                                  openProject: { if showsWorkspaceHome { openProject() } },
                                  findSession: focusSidebarSearch)
                    .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Remove the live session view before returning home. Its record may already be gone.
        .animation(showsHome || reduceMotion ? nil : .easeInOut(duration: 0.22), value: showsHome)
    }

    private func showTask(_ context: WorkContext, restoring: Bool = false) {
        dashboard.reveal(context, restoring: restoring)
        if dashboard.selectedContext == context { tabsModel.openTasks() }
    }

    private func taskNotices(for view: SessionPresentation) -> [ComposerNoticeItem] {
        guard let session = workspace.state.sessions.first(where: { $0.id == view.id }) else { return [] }
        let current = settings.taskTools.confirmedContext(for: session, instance: view.controller.runtimeInstanceID)
        let relations = dashboard.relations(projectID: session.projectID, anchor: .session(session.id), current: current)
        let segment = session.activeHistorySegment
        let selectable = dashboard.relations(projectID: session.projectID, anchor: .segment(segment), current: current)
        let options = liveGuidanceSession(segment) != nil && current == nil && selectable.count > 1 ? selectable : []
        let notices = ComposerNoticeItem.taskRelations(relations, guidanceOptions: options, chooseGuidance: { chosen in
            guard liveGuidanceSession(segment) != nil else { return }
            guidanceSelections[segment] = chosen
        }) { showTask($0) }
        return notices + [guidanceNotice(session, view: view)].compactMap { $0 }
    }

    private var visiblePlan: GuidanceEntry? {
        guard let ref = workspace.selected, liveGuidanceSession(ref.activeHistorySegment) != nil,
              let view = workspace.viewed else { return nil }
        let entries = settings.guidance.entries
        let projection = GuidancePresentation.select(derived: ruleGuidance(for: ref, view: view), entries: entries, session: ref,
                                                    canCreate: { settings.semanticGuidance.canCreate($0, workspace: workspace) })
        guard let (selected, state) = projection, state == .available, case .create = selected.item.action else { return nil }
        return entries[selected.item.key]
    }

    private func hasGuidanceHistory(_ segment: HistorySegment, reader: any HistoryReader) async -> Bool {
        do {
            if try await !reader.historyTail(segment, childID: nil, before: nil, limit: 1).messages.isEmpty { return true }
            return try await !reader.historyTurns(segment, childID: nil, after: nil, limit: 1).isEmpty
        } catch { return false }
    }

    private var guidanceHistoryTarget: HistorySegment? {
        guard let viewed = workspace.viewed, let ref = workspace.state.sessions.first(where: { $0.id == viewed.id }),
              !handoffCandidates(for: ref).isEmpty, liveGuidanceSession(ref.activeHistorySegment) != nil else { return nil }
        return ref.activeHistorySegment
    }

    private var guidanceOwnership: [String] {
        guard workspace.initialized else { return [] }
        return ["loaded"] + workspace.state.projects.map { $0.id.uuidString } +
            workspace.state.sessions.map { $0.id.uuidString + $0.projectID.uuidString }
    }

    private func restoreGuidance() async {
        guard workspace.initialized else { return }
        do {
            let journal = settings.guidance
            try journal.prune(sessions: workspace.state.sessions, projects: workspace.state.projects)
            guard let domain = workspace.tasks else { return }
            for entry in journal.entries.values where (entry.state == .unknown || (entry.state == .processing && journal.storageFailed)) {
                do { try await journal.recover(entry, domain: domain) } catch { continue }
            }
        } catch {
            // Original intent/receipt remains intact. The UI can query it again.
        }
    }

    private func liveGuidanceSession(_ segment: HistorySegment) -> SessionReference? {
        guard !preparingToQuit, modal == nil, actionAfterSheet == nil, imagePreview == nil,
              tabsModel.activeDestination == .session(segment.sessionID), workspace.viewed?.id == segment.sessionID,
              workspace.initialized, workspace.storageError == nil,
              let ref = workspace.state.sessions.first(where: { $0.id == segment.sessionID }),
              ref.activeHistorySegment == segment, ref.archivedAt == nil, ref.remoteHistoryDeleted != true else { return nil }
        return ref
    }

    private func handoffCandidates(for ref: SessionReference) -> [String] {
        guard !workspace.isRuntimeAvailable(ref.runtimeID), workspace.canConfigureSession(for: ref.id),
              workspace.handoffBlockReason(for: ref.id) == nil else { return [] }
        return workspace.availableRuntimeIDs.filter { $0 != ref.runtimeID }
    }

    private func ruleGuidance(for ref: SessionReference, view: SessionPresentation) -> GuidancePresentation? {
        guard workspace.tasks != nil, dashboard.state == .ready, !view.loading, view.loadError == nil,
              !workspace.isOperating(on: ref.id), !ref.submissions.contains(where: \.needsReview),
              view.controller.phase == .idle, view.controller.queue.isEmpty, view.controller.interactions.isEmpty else { return nil }
        let segment = ref.activeHistorySegment
        let current = settings.taskTools.confirmedContext(for: ref, instance: view.controller.runtimeInstanceID)
        let relations = dashboard.relations(projectID: ref.projectID, anchor: .segment(segment), current: current)
        let chosen = current ?? guidanceSelections[segment]
        let context = chosen.flatMap { id in relations.first { $0.id == id }?.id } ??
            (relations.count == 1 ? relations.first?.id : nil)
        guard let context, let task = dashboard.records.first(where: { $0.id == context.taskID }) else { return nil }
        let candidates = handoffCandidates(for: ref)
        if !workspace.isRuntimeAvailable(ref.runtimeID) {
            guard !candidates.isEmpty, readableGuidanceHistory == segment else { return nil }
        }
        return GuidancePresentation.derive(task: task, context: context, segment: segment, handoffAgents: candidates)
    }

    private func guidanceNotice(_ ref: SessionReference, view: SessionPresentation) -> ComposerNoticeItem? {
        let segment = ref.activeHistorySegment
        guard liveGuidanceSession(segment) != nil else { return nil }
        if let feedback = guidanceFeedback, feedback.segment == segment {
            return .init(id: "guidance-feedback", priority: 110, severity: feedback.failed ? .warning : .information,
                         text: feedback.text, interaction: .informational, dismiss: { guidanceFeedback = nil },
                         accessibilityID: "work-guidance")
        }
        let journal = settings.guidance
        let rule = ruleGuidance(for: ref, view: view)
        guard let (suggestion, storedState) = GuidancePresentation.select(derived: rule, entries: journal.entries, session: ref,
                canCreate: { planSummary?.key == $0.item.key && settings.semanticGuidance.canCreate($0, workspace: workspace) }) else { return nil }
        let state: GuidanceState = storedState == .processing && journal.storageFailed ? .unknown : storedState
        let entry = journal.entries[suggestion.item.key]
        let allowed: Bool
        let inspect: (() -> Void)?
        if case let .create(source, _, _, _) = suggestion.item.action {
            allowed = state == .unknown || (planSummary?.key == suggestion.item.key &&
                entry.map { settings.semanticGuidance.canCreate($0, workspace: workspace) } == true)
            inspect = {
                guard liveGuidanceSession(segment) != nil, source.segment == segment else { return }
                tabsModel.openHistory(.init(projectID: ref.projectID, anchor: .message(source)))
            }
        } else { allowed = true; inspect = nil }
        let revision = tabsModel.navigationRevision
        let summary = planSummary?.key == suggestion.item.key ? planSummary?.excerpt : nil
        let showManual = state == .failed && !allowed
        return suggestion.notice(state: state, actionable: allowed, manual: showManual, plan: summary, inspectSource: inspect, act: {
            if showManual {
                guard liveGuidanceSession(segment) != nil, tabsModel.navigationRevision == revision else { return }
                tabsModel.openTasks()
                return
            }
            Task { await handleGuidance(suggestion, state: state, navigation: revision) }
        }, dismiss: {
            guard liveGuidanceSession(segment) != nil else { return }
            do { try journal.dismiss(suggestion.item) }
            catch { showGuidanceFeedback(segment, String(localized: "未能保存建议操作"), failed: true) }
        })
    }

    private func handleGuidance(_ shown: GuidancePresentation, state: GuidanceState, navigation: UUID) async {
        let item = shown.item
        let journal = settings.guidance
        guard guidanceTap != item.key, tabsModel.navigationRevision == navigation,
              liveGuidanceSession(item.segment) != nil, let domain = workspace.tasks else { return }
        guidanceTap = item.key
        defer { if guidanceTap == item.key { guidanceTap = nil } }
        do {
            if state == .unknown, let entry = journal.entries[item.key], (entry.state == .unknown || (entry.state == .processing && journal.storageFailed)) {
                try await journal.recover(entry, domain: domain)
            } else if case .create = item.action {
                guard let entry = journal.entries[item.key], entry.item == item, entry.state == state,
                      settings.semanticGuidance.canCreate(entry, workspace: workspace) else { throw WorkRefusal.invalidTransition }
                try await settings.semanticGuidance.create(entry, workspace: workspace) {
                    tabsModel.navigationRevision == navigation && liveGuidanceSession(item.segment) != nil
                }
            } else {
                await dashboard.reload(projects: workspace.state.projects, domain: domain)
                guard tabsModel.navigationRevision == navigation, let ref = liveGuidanceSession(item.segment),
                      let view = workspace.viewed, ruleGuidance(for: ref, view: view)?.item == item else {
                    throw WorkRefusal.invalidTransition
                }
                switch item.action {
                case .start, .complete:
                    try await journal.submit(item, domain: domain)
                case .review, .choosePhase:
                    let pending = try journal.begin(item)
                    pendingGuidanceNavigation = pending
                    showTask(item.target)
                    if tabsModel.activeDestination != .tasks || dashboard.selectedContext != item.target {
                        settleGuidanceNavigation(pending, success: false)
                    }
                case .handoff:
                    let taskRoot = WorkContext(projectID: item.target.projectID, taskID: item.target.taskID)
                    guard let history = workspace.history, await hasGuidanceHistory(item.segment, reader: history),
                          try await domain.task(taskRoot, access: .init(userIn: taskRoot.projectID))?.revision == item.revision,
                          tabsModel.navigationRevision == navigation,
                          let ref = liveGuidanceSession(item.segment), let view = workspace.viewed,
                          ruleGuidance(for: ref, view: view)?.item == item else { throw WorkRefusal.invalidTransition }
                    let entry = try journal.begin(item)
                    pendingGuidanceNavigation = entry
                    handoffRoute = .init(operation: entry.operationID, segment: item.segment, navigation: navigation)
                case .create: break
                }
            }
            if journal.entries[item.key]?.state == .succeeded {
                showGuidanceFeedback(item.segment, String(localized: "建议操作已确认"), failed: false)
            } else if journal.entries[item.key]?.state == .invalidated {
                showGuidanceFeedback(item.segment, String(localized: "工作条件已变更，请核对最新状态。"), failed: true)
            }
        } catch {
            if journal.entries[item.key]?.state == .processing || journal.entries[item.key]?.state == .unknown { return }
            showGuidanceFeedback(item.segment, journal.storageFailed ? String(localized: "未能保存建议操作") :
                String(localized: "工作条件已变更，请核对最新状态。"), failed: true)
        }
    }

    private func settleGuidanceNavigation(_ entry: GuidanceEntry, success: Bool) {
        guard pendingGuidanceNavigation?.operationID == entry.operationID else { return }
        pendingGuidanceNavigation = nil
        handoffRoute = nil
        do { try settings.guidance.finish(entry, as: success ? .succeeded : .invalidated) }
        catch { showGuidanceFeedback(entry.item.segment, String(localized: "未能保存建议操作"), failed: true) }
    }

    private func verifyGuidanceNavigation(_ entry: GuidanceEntry, forDashboard: Bool) async {
        guard pendingGuidanceNavigation?.operationID == entry.operationID else { return }
        let item = entry.item
        let task = try? await workspace.tasks?.task(.init(projectID: item.target.projectID, taskID: item.target.taskID),
                                                    access: WorkAccess(userIn: item.target.projectID))
        let sameOrigin = workspace.state.sessions.contains {
            $0.activeHistorySegment == item.segment && $0.projectID == item.target.projectID && $0.archivedAt == nil
        }
        let reached = forDashboard ? tabsModel.activeDestination == .tasks && dashboard.selectedContext == item.target :
            handoffRoute?.matches(entry, destination: tabsModel.activeDestination, navigation: tabsModel.navigationRevision) == true &&
            workspace.state.sessions.first(where: { $0.activeHistorySegment == item.segment }).map {
                !handoffCandidates(for: $0).isEmpty
            } == true
        settleGuidanceNavigation(entry, success: reached && sameOrigin && task?.revision == item.revision)
    }

    private func showGuidanceFeedback(_ segment: HistorySegment, _ text: String, failed: Bool) {
        let token = UUID()
        guidanceFeedback = (token, segment, text, failed)
        Task {
            try? await Task.sleep(for: .seconds(5))
            if guidanceFeedback?.token == token { guidanceFeedback = nil }
        }
    }

    private func historyView(_ location: WorkHistoryLocation) -> some View {
        let session = workspace.state.sessions.first { $0.id == location.anchor.sessionID && $0.projectID == location.projectID }
        let task = dashboard.records.first { $0.id == location.origin?.taskID && $0.projectID == location.projectID }
        let originLabel = task.flatMap { task in
            location.origin?.phaseID.flatMap { id in task.phases.first { $0.id == id }?.facts.plan.title } ?? task.facts.plan.title
        }
        let revision = tabsModel.navigationRevision
        let invalid = task?.unavailable.contains(location.anchor) == true
        return WorkHistoryView(location: location, session: session, invalidated: invalid, reader: workspace.history,
                               relations: { dashboard.relations(projectID: location.projectID, anchor: location.anchor, current: nil, ancestors: $0) },
                               originLabel: originLabel, position: tabsModel.position(for: location), open: { anchor in
            guard tabsModel.activeHistory == location, workspace.state.sessions.contains(where: { $0.id == location.anchor.sessionID && $0.projectID == location.projectID }) else { return }
            tabsModel.openHistory(location.at(anchor), ifCurrent: revision)
        }, openTask: showTask, live: session.flatMap { ref in
            ref.archivedAt == nil && workspace.viewed?.id == ref.id ? { tabsModel.openConversation(ref.id) } : nil
        })
    }

    private func presentImagePreview(_ selection: ImagePreviewSelection) {
        guard modal == nil, actionAfterSheet == nil, !preparingToQuit else { return }
        var selection = selection
        if selection.toolResult != nil {
            guard let session = workspace.viewed else { return }
            selection.toolResult?.includesItem = session.transcriptItemValidator
        }
        guard selection.isCurrent else { return }
        imagePreview = selection
    }

    private func openTranscriptFile(_ rawURL: URL) {
        openTranscriptFile(rawURL, projectOnly: false)
    }

    private func openTranscriptFile(_ rawURL: URL, projectOnly: Bool) {
        guard !filesAreBlocked else { return }
        let fileURL = TranscriptFileOpener.withoutFragment(rawURL)
        let line = TranscriptFileOpener.lineReference(in: rawURL)
        let fileOpen = settings.fileOpen
        let location = projectLocation(for: fileURL)
        if projectOnly, location == nil { return }
        let sessionID = workspace.viewed?.id
        let visibility = projectFiles.visibilityRevision
        let isCurrent = tabsModel.beginLinkedFileOpen {
            guard !filesAreBlocked, workspace.viewed?.id == sessionID,
                  projectFiles.visibilityRevision == visibility else { return false }
            let current = projectLocation(for: fileURL)
            return current?.0.id == location?.0.id && current?.1 == location?.1
        }
        Task {
            if let (project, directory, path) = location {
                let outcome = await tabsModel.openLinkedFile(project: project, rootPath: directory, path: path,
                                                             line: line, isCurrent: isCurrent)
                guard case .unavailable = outcome else { return }
            }
            guard !projectOnly else { return }
            let request = TranscriptFileOpener.Request(url: fileURL, contextIsCurrent: isCurrent) {
                await Task.detached { FileManager.default.fileExists(atPath: fileURL.path) }.value
            }
            await TranscriptFileOpener.open(request, line: line, configuration: fileOpen)
        }
    }

    private func projectLocation(for fileURL: URL) -> (ProjectRecord, String, ProjectFilePath)? {
        // Prefer the viewed session's working directory to the project's root.
        if let viewed = workspace.viewed,
           let session = workspace.state.sessions.first(where: { $0.id == viewed.id }),
           let project = workspace.state.projects.first(where: { $0.id == session.projectID }),
           let dir = workspace.workingDirectory(for: viewed.id),
           let rel = ProjectFilePath.relativePath(from: fileURL, within: dir) {
            return (project, dir, rel)
        }
        for project in workspace.state.projects {
            if let rel = ProjectFilePath.relativePath(from: fileURL, within: project.path) {
                return (project, project.path, rel)
            }
        }
        return nil
    }

    private func openHandoffFile(_ path: ProjectFilePath, from directory: URL,
                                 for sessionID: UUID) async -> WorkbenchTabsModel.LinkedFileOpenOutcome {
        guard !Task.isCancelled, !filesAreBlocked, workspace.viewed?.id == sessionID else { return .cancelled }
        let dirPath = directory.standardizedFileURL.path
        let project = workspace.state.projects.first {
            URL(fileURLWithPath: $0.path, isDirectory: true).standardizedFileURL.path == dirPath
        } ?? workspace.selectedProject
        guard let project else { return .unavailable(.rootUnavailable) }
        let visibility = projectFiles.visibilityRevision
        let isCurrent = tabsModel.beginLinkedFileOpen {
            !filesAreBlocked && workspace.viewed?.id == sessionID && projectFiles.visibilityRevision == visibility
        }
        return await tabsModel.openLinkedFile(project: project, rootPath: dirPath, path: path, isCurrent: isCurrent)
    }

    private func presentToolFailures(_ failures: [TranscriptItem]) {
        guard modal == nil, actionAfterSheet == nil, !preparingToQuit, !failures.isEmpty else { return }
        modal = .toolFailures(failures)
    }

    private func presentTaskPlan(_ controller: SessionController) {
        guard modal == nil, actionAfterSheet == nil, !preparingToQuit, controller.hasTaskPlans else { return }
        modal = .taskPlan(controller)
    }

    private var canOpenProjectOrCreateSession: Bool {
        !filesAreBlocked && !isOpeningProjectOrCreatingSession && workspace.canManageProjects
    }

    private func focusSidebarSearch() {
        guard showsWorkspaceHome, !filesAreBlocked else { return }
        workspaceHomeCreationFailed = false
        sidebarVisibility = .all
        sidebarSearchFocusRequested = true
    }

    private func openProject() {
        guard canOpenProjectOrCreateSession else { return }
        workspaceHomeCreationFailed = false
        isOpeningProjectOrCreatingSession = true
        guard let url = settings.pickProject() else {
            isOpeningProjectOrCreatingSession = false
            return
        }
        let revision = tabsModel.navigationRevision
        Task {
            defer { isOpeningProjectOrCreatingSession = false }
            guard let project = await workspace.addProject(url), revision == tabsModel.navigationRevision else { return }
            if workspace.defaultRuntimeID == nil { presentSettings(.providers) }
            if let selected = workspace.selected, selected.projectID == project {
                tabsModel.openConversation(selected.id)
                sidebarFilter.reveal(in: project)
                sidebarVisibility = .all
            }
        }
    }
    private func requestACPHistory() {
        guard !preparingToQuit, modal == nil, workspace.canManageProjects,
              let projectID = sidebarFilter.projectID ?? workspace.selectedProject?.id ?? workspace.state.projects.first?.id,
              let project = workspace.state.projects.first(where: { $0.id == projectID }) else { return }
        let directory = workspace.selected.flatMap { session in
            session.projectID == projectID ? workspace.workingDirectory(for: session.id) : nil
        } ?? project.path
        modal = .importACPHistory(projectID, directory)
    }

    private func requestNewSession(fromWorkspaceHome: Bool = false) {
        guard canOpenProjectOrCreateSession, !fromWorkspaceHome || showsWorkspaceHome else { return }
        if fromWorkspaceHome { workspaceHomeCreationFailed = false }
        guard workspace.defaultRuntimeID != nil else { presentSettings(.providers); return }
        let projects = workspace.state.projects
        guard !projects.isEmpty else { openProject(); return }
        let context = sidebarFilter.projectID ?? workspace.selectedProject?.id
        let explicitProject = projects.first { $0.id == context }?.id
        let soleHomeProject = fromWorkspaceHome && projects.count == 1 ? projects.first?.id : nil
        if let project = explicitProject ?? soleHomeProject {
            createSession(in: project, showsSidebar: false, fromWorkspaceHome: fromWorkspaceHome)
        } else {
            modal = .chooseSessionProject(fromWorkspaceHome: fromWorkspaceHome)
        }
    }

    private func projectSelectionSheet(fromWorkspaceHome: Bool) -> some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            Text("选择新会话的项目").zivviFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                VStack(spacing: ZivviSpacing.menuItemGap) {
                    ForEach(workspace.state.projects) { project in
                        Button {
                            actionAfterSheet = { createSession(in: project.id, fromWorkspaceHome: fromWorkspaceHome) }
                            modal = nil
                        } label: {
                            FlatMenuRow(title: Text(verbatim: project.displayName))
                        }
                        .help(project.path)
                        .accessibilityIdentifier("new-session-\(project.id)")
                    }
                }
            }
            .frame(maxHeight: 260)
            VStack(spacing: ZivviSpacing.dialogItemGap) {
                ZivviDivider()
                HStack {
                    Spacer()
                    Button("取消", role: .cancel) { modal = nil }
                        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .buttonStyle(FlatControlButtonStyle())
        .padding(20)
        .frame(width: 380)
    }

    private func presentConfirmation(_ request: ConfirmationRequest) {
        guard !preparingToQuit, modal == nil else { return }
        modal = .confirmation(request)
    }

    private func requestSessionManagement(_ action: SessionManagementAction, id: UUID) {
        guard !preparingToQuit, modal == nil, actionAfterSheet == nil,
              let session = workspace.state.sessions.first(where: { $0.id == id }) else { return }
        sessionManagementError = nil
        switch action {
        case .archive:
            if let reason = workspace.sessionArchiveBlockReason(for: session) {
                sessionManagementError = String(localized: reason)
                return
            }
            func archive(confirm: Bool) {
                Task {
                    if await workspace.setSessionArchived(id, archived: true, confirmRelease: confirm) { lastArchivedSessionID = id }
                    else if workspace.storageError == nil { sessionManagementError = String(localized: "无法归档会话，请重试。") }
                }
            }
            if workspace.archiveRequiresConfirmation(id) {
                presentConfirmation(ConfirmationRequest(title: "归档后无法继续此会话？",
                    message: "历史记录仍可查看。", confirmTitle: "归档", defaultsToCancel: true) { archive(confirm: true) })
            } else {
                archive(confirm: false)
            }
        case .forceEnd:
            Task { await confirmForceEnd(id) }
        case .confirmRetirement:
            guard workspace.retirementRequiresConfirmation(id) else { return }
            presentConfirmation(ConfirmationRequest(title: "应用智能体配置并结束此会话？",
                message: "关闭后无法继续此会话。历史记录和草稿仍可查看。", confirmTitle: "结束会话",
                defaultsToCancel: true) { Task { await workspace.confirmRetirement(id) } })
        case .deleteRemoteHistory:
            guard remoteHistoryDeletionID == nil,
                  let target = workspace.remoteHistoryDeletionTarget(for: id) else { return }
            let agent = CodingAgentLabel.displayName(for: target.agentID, agents: settings.acpAgents)
            let revision = settings.acpConfigurationRevision(for: target.agentID)
            presentConfirmation(ConfirmationRequest(
                title: "从 Agent 历史删除？",
                message: "将从「\(agent)」删除「\(session.displayTitle)」。本地记录和草稿将保留为只读。",
                confirmTitle: "删除 Agent 历史",
                defaultsToCancel: true
            ) {
                guard !preparingToQuit, modal == nil, remoteHistoryDeletionID == nil else { return }
                modal = .deleteACPHistory(id: UUID(), target: target, revision: revision, title: session.displayTitle)
            })
        case .deleteDraft:
            guard workspace.canDeleteDraft(session) else { return }
            if workspace.hasDraft(session) {
                presentConfirmation(ConfirmationRequest(
                    title: "删除草稿？",
                    message: "将删除该会话的未发送内容和附件引用。",
                    confirmTitle: "删除草稿",
                    defaultsToCancel: true
                ) { deleteLocalDraft(id, discardContents: true) })
            } else {
                deleteLocalDraft(id, discardContents: false)
            }
        }
    }

    private func confirmForceEnd(_ id: UUID, sharedOnly: Bool = false) async {
        guard let controller = workspace.execution(for: id) else { return }
        guard let impact = await controller.sharedConnectionImpact() else {
            if !sharedOnly { _ = await workspace.disconnect(id, force: true) }
            return
        }
        let affected = workspace.state.sessions.compactMap { session -> String? in
            guard let active = workspace.execution(for: session.id), let runtimeID = active.runtimeInstanceID,
                  impact.runtimeIDs.contains(runtimeID) else { return nil }
            if active.interactions.contains(where: \.isPermissionApproval) {
                return String(localized: "\(session.displayTitle)（等待审批）")
            }
            if active.phase.isActive { return String(localized: "\(session.displayTitle)（运行中）") }
            return session.displayTitle
        }
        let list = affected.joined(separator: "\n")
        presentConfirmation(ConfirmationRequest(title: "结束共享 ACP 进程？",
            message: "以下会话将断开：\n\(list)", confirmTitle: "结束进程", defaultsToCancel: true) {
            Task {
                do {
                    if try await controller.forceEndSharedConnection(matching: impact) == false {
                        await confirmForceEnd(id, sharedOnly: true)
                    }
                } catch {
                    sessionManagementError = (error as? RuntimeFailure)?.detail ?? error.localizedDescription
                }
            }
        })
    }

    private func deleteLocalDraft(_ id: UUID, discardContents: Bool) {
        Task {
            if !(await workspace.deleteDraft(id, discardContents: discardContents)), workspace.storageError == nil {
                sessionManagementError = String(localized: "无法删除草稿，请重试。")
            }
        }
    }

    private func undoArchive(_ id: UUID) {
        sessionManagementError = nil
        Task {
            if await workspace.setSessionArchived(id, archived: false) {
                if lastArchivedSessionID == id { lastArchivedSessionID = nil }
            } else if workspace.storageError == nil {
                sessionManagementError = String(localized: "无法取消归档，请重试。")
            }
        }
    }

    private func openArchivedSession(_ id: UUID) {
        guard !preparingToQuit, case .settings = modal else { return }
        actionAfterSheet = { tabsModel.reveal(id, in: workspace) }
        modal = nil
    }

    private func prepareToQuit(restarting: Bool) {
        guard !preparingToQuit else { return }
        preparingToQuit = true
        let requestTermination = {
            terminate(restarting) {
                preparingToQuit = false
            }
        }
        // AppKit cannot terminate while a workbench sheet is attached.
        if modal != nil || actionAfterSheet != nil {
            actionAfterSheet = requestTermination
            modal = nil
        } else {
            requestTermination()
        }
    }

    private func sheetDidDismiss() {
        let action = actionAfterSheet
        actionAfterSheet = nil
        if let action { action() }
        else { presentCurrentInteractionIfPossible() }
    }
    private func createSession(in project: UUID, showsSidebar: Bool = true, fromWorkspaceHome: Bool = false) {
        guard !fromWorkspaceHome || showsWorkspaceHome else { return }
        guard canOpenProjectOrCreateSession else {
            if fromWorkspaceHome { workspaceHomeCreationFailed = true }
            return
        }
        guard let runtimeID = workspace.defaultRuntimeID else { presentSettings(.providers); return }
        let focusCheck = fromWorkspaceHome ? initialComposerFocusCheck() : nil
        let navigationRevision = tabsModel.navigationRevision
        let initialSidebarFilter = sidebarFilter
        let initialSidebarVisibility = sidebarVisibility
        let validateProject: (@MainActor (ProjectRecord) async -> Bool)? =
            fromWorkspaceHome ? validateWorkspaceHomeProject : nil
        isOpeningProjectOrCreatingSession = true
        Task {
            defer { isOpeningProjectOrCreatingSession = false }
            guard let id = await workspace.createSession(in: project, runtimeID: runtimeID,
                                                         shouldSelect: { navigationRevision == tabsModel.navigationRevision },
                                                         validateProject: validateProject) else {
                if fromWorkspaceHome && showsWorkspaceHome && !filesAreBlocked { workspaceHomeCreationFailed = true }
                return
            }
            workspaceHomeCreationFailed = false
            guard workspace.state.selectedSessionID == id, navigationRevision == tabsModel.navigationRevision else { return }
            tabsModel.openConversation(id)
            if !fromWorkspaceHome || sidebarFilter == initialSidebarFilter { sidebarFilter.reveal(in: project) }
            if showsSidebar, !fromWorkspaceHome || sidebarVisibility == initialSidebarVisibility { sidebarVisibility = .all }
            if let focusCheck { newSessionFocus = (id, focusCheck) }
        }
    }

    private func initialComposerFocusCheck() -> (() -> Bool)? {
        guard let window = NSApp.keyWindow else { return nil }
        return { [weak window, weak responder = window.firstResponder] in
            guard let window, window === NSApp.keyWindow else { return false }
            // The initiating control may disappear with the home page, leaving the window itself focused.
            return window.firstResponder === responder || window.firstResponder === window
        }
    }

    private func validateWorkspaceHomeProject(_ project: ProjectRecord) async -> Bool {
        guard showsWorkspaceHome, !filesAreBlocked else { return false }
        let root = try? await ProjectFilesReader().bindRoot(at: project.path)
        guard showsWorkspaceHome, !filesAreBlocked else { return false }
        guard root != nil else {
            guard workspace.state.projects.first(where: { $0.id == project.id })?.path == project.path else { return false }
            presentConfirmation(ConfirmationRequest(
                title: "无法新建会话",
                message: "项目「\(project.displayName)」的目录不可用。请重新定位项目后重试。",
                confirmTitle: "打开项目设置",
                destructive: false
            ) { presentSettings(.projects, preferredProjectID: project.id) })
            return false
        }
        return true
    }

    private func presentSettings(_ section: SettingsSection, preferredProjectID: UUID? = nil) {
        guard !preparingToQuit, modal == nil else { return }
        providerConnectionRequest = nil
        modal = .settings(section, preferredProjectID: preferredProjectID)
    }

    private func presentConnectionSettings(for runtimeID: String) {
        guard !preparingToQuit,
              ProviderConnectionRequest.hasDestination(for: runtimeID, agents: settings.acpAgents) else { return }
        let nextRequest = ProviderConnectionRequest(runtimeID: runtimeID,
                                                    sequence: (providerConnectionRequest?.sequence ?? 0) + 1)
        if case .settings = modal {
            providerConnectionRequest = nextRequest
        } else if modal == nil {
            providerConnectionRequest = nextRequest
            modal = .settings(.providers)
        }
    }

    @ViewBuilder private var backgroundRuns: some View {
        let ids = tabsModel.backgroundRuns(in: workspace)
        if ids.count > 3 {
            ScrollView {
                LazyVStack(spacing: 0) { backgroundRunRows(ids) }
            }
            .frame(height: 96)
        } else {
            backgroundRunRows(ids)
        }
    }

    private func backgroundRunRows(_ ids: [UUID]) -> some View {
        ForEach(ids, id: \.self) { id in
            ActiveRunBanner(workspace: workspace, sessionID: id, selectSession: { tabsModel.reveal(id, in: workspace) }, presentInteraction: { presentInteraction(for: id) })
                .frame(maxWidth: WorkbenchReadingColumn.maximumWidth)
                .padding(.horizontal, WorkbenchReadingColumn.minimumGutter)
                .frame(maxWidth: .infinity)
        }
    }

    private var shouldKeepPresentedInteraction: Bool {
        guard case .interaction(let request, let controller, _, _) = modal else { return true }
        return controller.didExpire(request) ||
            controller.interactions.contains { $0.id == request.id && $0.instanceID == request.instanceID }
    }

    private var automaticInteraction: RuntimeInteraction? {
        guard !tabsModel.browsingSavedWork, !preparingToQuit, let id = workspace.viewed?.id,
              id == workspace.selected?.id, let controller = workspace.execution(for: id),
              controller.phase != .stopping else { return nil }
        return controller.interactions.first
    }

    private var workbenchCanPresentInteraction: Bool {
        guard appearsActive, NSApp.isActive, NSApp.modalWindow == nil, let window = NSApp.keyWindow else { return false }
        return window.attachedSheet == nil && window.sheetParent == nil
    }

    private func presentCurrentInteractionIfPossible() {
        guard canAutomaticallyPresentInteraction?() ?? workbenchCanPresentInteraction,
              let request = automaticInteraction, request.authenticationMethods.isEmpty,
              request.id != lastPresentedInteractionID,
              let id = workspace.viewed?.id else { return }
        presentInteraction(for: id)
    }

    private func presentInteraction(for id: UUID) {
        guard !preparingToQuit, modal == nil, actionAfterSheet == nil, let controller = workspace.execution(for: id),
              controller.phase != .stopping, let request = controller.interactions.first,
              request.expiresAt > Date() else { return }
        let session = workspace.state.sessions.first { $0.id == id }
        let title = session?.displayTitle ?? String(localized: "执行会话")
        lastPresentedInteractionID = request.id
        let projectDirectory = session.flatMap { session in
            workspace.state.projects.first { $0.id == session.projectID }?.path
        }
        modal = .interaction(request, controller, title, projectDirectory: projectDirectory)
    }
}

struct SessionDetail: View {
    @State private var continuationReview: WorkContinuationRoute?
    let workspace: WorkspaceController
    let settings: AppSettings
    let presentation: SessionPresentation
    var taskNotices: [ComposerNoticeItem] = []
    var guidedHandoff: GuidanceHandoffRoute? = nil
    var handoffPresentation: ((GuidanceHandoffRoute, Bool) async -> Void)? = nil
    var openSavedChild: ((HistoryChild) -> Void)? = nil
    var windowScrollState: TranscriptScrollState? = nil
    var blocksComposerPanels = false
    var excludedTrailingWidth: CGFloat = 0
    let openConnectionSettings: (String) -> Void
    let presentConfirmation: (ConfirmationRequest) -> Void
    var presentToolFailures: ([TranscriptItem]) -> Void = { _ in }
    var presentTaskPlan: (SessionController) -> Void = { _ in }
    var presentInteraction: (() -> Void)? = nil
    var onOpenFile: ((URL) -> Void)? = nil
    var onOpenToolDiff: ((TranscriptItem, String?) -> Void)? = nil
    var onOpenHandoffFile: HandoffFileOpener? = nil
    var onPreviewImage: ((ImagePreviewSelection) -> Void)? = nil
    private struct SessionLoginTarget: Identifiable, Equatable {
        let sessionID: UUID
        let runtimeID: String
        let projectID: UUID
        let handoffID: UUID?
        let directory: String?
        var id: UUID { sessionID }
    }

    private struct AuthenticationSend {
        let target: SessionLoginTarget
        let prompt: UserPrompt
        let selection: RuntimeSelection?

        func matches(_ reference: SessionReference) -> Bool {
            if let pending = reference.pendingSelection { return pending == selection }
            guard let selection else { return true }
            guard let applied = reference.selection, selection.modelIdentity == applied.modelIdentity else { return false }
            return selection.thinking == nil || RuntimeConfigurationID.matches(selection.thinking, applied.thinking)
        }
    }

    @State private var sessionLogin: SessionLoginTarget?
    @State private var unsentAuthenticationPrompt: AuthenticationSend?
    @State private var recoveryTask: Task<Void, Never>?

    @State private var enteredAsLocalDraft: Bool?
    @State private var hasShownConversation = false
    @State private var extensionStatusExpanded = false
    @State private var autoConnectAttempted = false
    @State private var isDiscoveringACPControls = false
    @State private var isSubmitting = false
    @State private var isPlanDismissed = false
    @State private var isCachedHistoryDismissed = false
    @State private var isComposerFocused = false
    @State private var historyEditTask: Task<Void, Never>?
    @State private var historyEditError: String?
    @State private var fallbackScrollState = TranscriptScrollState()
    private var transcriptScrollState: TranscriptScrollState { windowScrollState ?? fallbackScrollState }

    var reference: SessionReference? { workspace.state.sessions.first { $0.id == presentation.id } }
    func connectionSettingsRuntimeID(agents: [RuntimeAgentProfile]) -> String? {
        guard let reference, let failure = presentation.controller.failure,
              workspace.storageError == nil,
              failure.kind == .authentication || (presentation.controller.connection == .disconnected &&
                  (failure.kind == .setup || failure.kind == .unsupportedVersion)),
              ProviderConnectionRequest.hasDestination(for: reference.runtimeID, agents: agents) else { return nil }
        return reference.runtimeID
    }

    private var isArchived: Bool { reference?.archivedAt != nil }
    private var isLocalDraftAtEntry: Bool {
        guard let reference else { return false }
        return !reference.hasBoundRuntime &&
            reference.submissions.isEmpty && presentation.controller.recoveredDrafts.isEmpty
    }

    private var starterProject: ProjectRecord? {
        guard !isArchived, enteredAsLocalDraft ?? isLocalDraftAtEntry,
              !hasShownConversation, let reference, presentation.controller.transcript.isEmpty,
              presentation.frozenRows.isEmpty, reference.handoff == nil,
              presentation.controller.transcriptTurnStarts.isEmpty,
              !presentation.loading, presentation.loadError == nil, presentation.executionIssue == nil,
              !reference.submissions.contains(where: \.needsReview) else { return nil }
        return workspace.state.projects.first { $0.id == reference.projectID }
    }

    var canSend: Bool {
        guard !isDiscoveringACPControls, workspace.initialized, workspace.storageError == nil,
              !workspace.isOperating(on: presentation.id), !presentation.loading,
              presentation.loadError == nil, presentation.executionIssue == nil,
              reference?.submissions.contains(where: \.needsReview) != true else { return false }
        if let handoff = reference?.handoff, !handoff.delivered, handoff.firstSubmissionID != nil { return false }
        if let continuation = reference?.workContinuation, !continuation.delivered, continuation.submissionID != nil { return false }
        if workspace.execution(for: presentation.id) != nil, presentation.controller.connection == .connected {
            if reference?.pendingSelection != nil, presentation.controller.phase.isActive || !presentation.controller.queue.isEmpty { return false }
            return presentation.controller.canSend
        }
        return presentation.controller.draftPrompt.hasContent
    }
    var sessionConfigurationDisabled: Bool {
        !workspace.canConfigureSession(for: presentation.id)
    }
    var currentModel: ComposerModel? {
        if let pending = reference?.pendingSelection {
            return .init(provider: pending.provider, name: reference?.pendingModelName ?? pending.modelID,
                         thinking: pending.thinking ?? String(localized: "默认"), pending: true)
        }
        if let live = presentation.controller.session, let provider = live.provider {
            return .init(provider: provider, name: live.model, thinking: live.thinking ?? "—", pending: false)
        }
        if let saved = reference?.selection {
            return .init(provider: saved.provider, name: reference?.modelName ?? saved.modelID,
                         thinking: saved.thinking ?? String(localized: "默认"), pending: false)
        }
        return nil
    }
    private func addFiles() {
        let controller = presentation.controller
        guard !controller.isDraftEditingLocked else { return }
        let directory = workspace.workingDirectory(for: presentation.id).map { URL(fileURLWithPath: $0) }
        Task {
            let files = await settings.pickFiles(in: directory)
            guard !controller.isDraftEditingLocked else { return }
            for file in files.map(\.standardizedFileURL) where !controller.draftFiles.contains(file) {
                controller.draftFiles.append(file)
            }
        }
    }
    private var loginTarget: SessionLoginTarget? {
        guard let reference else { return nil }
        return .init(sessionID: reference.id, runtimeID: reference.runtimeID, projectID: reference.projectID,
                     handoffID: reference.handoff?.id,
                     directory: workspace.workingDirectory(for: reference.id))
    }

    private func send() {
        guard !isSubmitting, !isDiscoveringACPControls else { return }
        let prompt = presentation.controller.draftPrompt
        let retry = loginTarget.map {
            AuthenticationSend(target: $0, prompt: prompt, selection: reference?.pendingSelection ?? reference?.selection)
        }
        unsentAuthenticationPrompt = nil
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            await workspace.send(presentation.id, submitted: prompt, authenticationRequiredBeforeSubmission: {
                guard let retry, retry.target == loginTarget, workspace.viewed?.id == retry.target.sessionID else { return }
                unsentAuthenticationPrompt = retry
            })
        }
    }

    private func resumeAfterLogin(_ target: SessionLoginTarget) {
        sessionLogin = nil
        guard target == loginTarget, workspace.viewed?.id == target.sessionID,
              workspace.selected?.id == target.sessionID, !workspace.isShuttingDown else { return }
        let controller = presentation.controller
        let retry = unsentAuthenticationPrompt
        unsentAuthenticationPrompt = nil
        recoveryTask?.cancel()
        recoveryTask = Task {
            guard !Task.isCancelled, target == loginTarget, workspace.viewed?.id == target.sessionID else { return }
            if let retry, retry.target == target, canResume(retry) {
                await workspace.send(target.sessionID, submitted: retry.prompt, canResumeAfterAuthentication: {
                    canResume(retry)
                }, authenticationRequiredBeforeSubmission: {
                    if canResume(retry) { unsentAuthenticationPrompt = retry }
                })
            } else if !controller.commandPending, !controller.phase.isActive {
                if workspace.canActivateACPComposerControls(for: target.sessionID) {
                    await workspace.activateACPComposerControls(for: target.sessionID)
                } else if controller.connection == .disconnected {
                    await workspace.activate(target.sessionID)
                }
            }
        }
    }

    private func canResume(_ retry: AuthenticationSend) -> Bool {
        let controller = presentation.controller
        guard let reference else { return false }
        return !workspace.isShuttingDown && loginTarget == retry.target
            && workspace.viewed?.id == retry.target.sessionID && workspace.selected?.id == retry.target.sessionID
            && retry.matches(reference)
            && controller.draft == retry.prompt.text && controller.draftFiles == retry.prompt.files
            && controller.mode == retry.prompt.mode
    }

    private var canSyncCachedHistory: Bool {
        workspace.initialized && workspace.storageError == nil &&
            !isArchived && !blocksComposerPanels && !sessionConfigurationDisabled &&
            !workspace.isOperating(on: presentation.id) &&
            presentation.controller.connection == .disconnected &&
            presentation.executionIssue == nil &&
            !presentation.loading && presentation.loadError == nil &&
            presentation.controller.showingCachedHistory
    }

    private func autoConnectOnInputFocus() {
        guard !autoConnectAttempted,
              workspace.initialized,
              workspace.storageError == nil,
              !isArchived,
              !blocksComposerPanels,
              !sessionConfigurationDisabled,
              !workspace.isOperating(on: presentation.id),
              presentation.controller.connection == .disconnected,
              presentation.controller.failure == nil,
              reference?.handoff?.delivered != false,
              presentation.executionError == nil,
              presentation.executionIssue == nil,
              !presentation.loading,
              presentation.loadError == nil,
              presentation.controller.showingCachedHistory || reference?.hasBoundRuntime == true else { return }
        autoConnectAttempted = true
        Task { await workspace.activate(presentation.id) }
    }
    private func discoverACPControls() {
        guard !blocksComposerPanels, !isSubmitting, !isDiscoveringACPControls,
              workspace.canActivateACPComposerControls(for: presentation.id) else { return }
        isDiscoveringACPControls = true
        Task {
            defer { isDiscoveringACPControls = false }
            await workspace.activateACPComposerControls(for: presentation.id)
        }
    }

    private var retryableModelPrompt: UserPrompt? {
        guard !workspace.isOperating(on: presentation.id), !blocksComposerPanels,
              reference?.submissions.contains(where: \.needsReview) == false else { return nil }
        return workspace.execution(for: presentation.id)?.retryableModelPrompt
    }

    private func confirmModelRetry(_ prompt: UserPrompt) {
        presentConfirmation(ConfirmationRequest(
            title: "重试上一条任务？", message: "将重新发送上一条消息。本轮已执行的操作不会撤销。",
            confirmTitle: "重试"
        ) {
            Task {
                guard retryableModelPrompt?.id == prompt.id else { return }
                await workspace.send(presentation.id, submitted: .init(text: prompt.text, mode: prompt.mode, files: prompt.files))
            }
        })
    }

    private func confirmApprovalTimeoutRecovery(_ recovery: ApprovalTimeoutRecovery) {
        guard !blocksComposerPanels, workspace.approvalTimeoutRecovery(for: presentation.id) == recovery else { return }
        presentConfirmation(ConfirmationRequest(
            title: "继续刚才的任务？",
            message: "将在当前会话发起新一轮，继续处理剩余事项。已执行的操作会保留，需要审批时会重新请求。",
            confirmTitle: "确定", destructive: false, cancelTitle: "稍后", defaultsToCancel: true,
            alternative: .init(title: "查看审批记录", treatment: .outlined) {
                guard workspace.viewed?.id == presentation.id,
                      presentation.controller.transcript.contains(where: { $0.timelineID == recovery.recordID }) else { return }
                transcriptScrollState.revealApprovalRecord(recovery.recordID)
            }
        ) {
            Task { await workspace.continueAfterApprovalTimeout(recovery, in: presentation.id) }
        })
    }

    private var canEditHistoryMessage: Bool {
        !isArchived && !presentation.controller.isDraftEditingLocked &&
            (reference?.isACPRuntime != true || presentation.executionIssue == nil)
    }

    private func handleEditUserMessage(_ item: TranscriptItem) {
        guard canEditHistoryMessage, item.canRestoreToDraft else { return }
        historyEditTask?.cancel()
        historyEditTask = nil
        historyEditError = nil
        let hasExistingDraft = !presentation.controller.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !presentation.controller.draftFiles.isEmpty
        if hasExistingDraft {
            presentConfirmation(ConfirmationRequest(
                title: "替换当前草稿？", message: "当前输入框已有未发送的草稿，替换为所选消息内容？",
                confirmTitle: "替换草稿"
            ) { applyEdit(item) })
        } else {
            applyEdit(item)
        }
    }
    private func applyEdit(_ item: TranscriptItem) {
        let controller = presentation.controller
        guard workspace.viewed?.id == presentation.id, canEditHistoryMessage, item.canRestoreToDraft,
              presentation.containsTranscriptItem(item) else { return }
        historyEditTask?.cancel()
        historyEditTask = nil
        let text = item.editableText
        let files = item.editableFiles
        let images = item.images.map(\.data)
        func restore() {
            controller.draft = text
            controller.draftFiles = files
            workspace.focusInput()
        }
        guard !images.isEmpty else { restore(); return }
        guard let imageFiles = item.confirmedReplayImageFiles else { return }
        let draft = controller.draft
        let draftFiles = controller.draftFiles
        historyEditTask = Task {
            let verification = Task.detached(priority: .utility) {
                TranscriptImageFiles.containsInOrder(images, in: imageFiles)
            }
            let hasMatchingImages = await withTaskCancellationHandler {
                await verification.value
            } onCancel: {
                verification.cancel()
            }
            guard !Task.isCancelled, workspace.viewed?.id == presentation.id, canEditHistoryMessage,
                  presentation.containsTranscriptItem(item),
                  item.editableFiles == files, item.images.map(\.data) == images,
                  item.confirmedReplayImageFiles == imageFiles,
                  controller.draft == draft, controller.draftFiles == draftFiles else { return }
            guard hasMatchingImages else {
                historyEditError = String(localized: "图片附件已变化，草稿保持原样。")
                return
            }
            restore()
        }
    }

    private var shouldAcknowledgeUnreadOnClick: Bool {
        reference?.hasUnreadCompletion == true &&
            workspace.state.selectedSessionID == presentation.id &&
            !blocksComposerPanels &&
            !presentation.loading &&
            presentation.loadError == nil
    }

    var body: some View {
        detailContent
        .background {
            SessionDetailClickMonitor(
                active: shouldAcknowledgeUnreadOnClick,
                excludedTrailingWidth: excludedTrailingWidth
            ) {
                workspace.acknowledgeUnreadCompletion(for: presentation.id)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onAppear {
            if enteredAsLocalDraft == nil { enteredAsLocalDraft = isLocalDraftAtEntry }
        }
        .sheet(item: $sessionLogin) { target in
            ACPAuthenticationView(settings: settings, agentID: target.runtimeID,
                                  agentName: workspace.runtimeDisplayName(for: target.runtimeID)) {
                resumeAfterLogin(target)
            } onCancel: {
                sessionLogin = nil
                unsentAuthenticationPrompt = nil
            }
            .padding(22)
            .frame(width: 520)
            .flatPanelContent()
        }
        .onChange(of: loginTarget) {
            sessionLogin = nil
            recoveryTask?.cancel()
            unsentAuthenticationPrompt = nil
        }
        .onDisappear {
            recoveryTask?.cancel()
            historyEditTask?.cancel()
            historyEditTask = nil
        }
        .onChange(of: presentation.controller.transcript.isEmpty) { _, empty in
            if !empty { hasShownConversation = true }
        }
        .onChange(of: presentation.controller.extensionStatus.isEmpty) { _, empty in
            if empty { extensionStatusExpanded = false }
        }
        .onChange(of: presentation.controller.connection) { _, connection in
            if connection == .connected { autoConnectAttempted = false }
        }
    }

    private var isStarterIdlePaused: Bool {
        isComposerFocused || !presentation.controller.draft.isEmpty
    }

    private var detailContent: some View {
        let isStarter = starterProject != nil
        return SessionDetailLayout(isStarter: isStarter) {
            if isStarter {
                SessionStarterTitle(isIdlePaused: isStarterIdlePaused)
            } else {
                historyContent
            }
        } footer: { viewportHeight in
            footerContent(viewportHeight: viewportHeight, isStarter: isStarter)
        }
        .onChange(of: presentation.controller.plan) { _, _ in isPlanDismissed = false }
        .onChange(of: presentation.controller.identifiedPlans) { _, _ in isPlanDismissed = false }
        .onChange(of: presentation.controller.showingCachedHistory) { _, showing in
            if !showing { isCachedHistoryDismissed = false }
        }
    }

    private var historyContent: some View {
        let editUserMessage: ((TranscriptItem) -> Void)?
        if canEditHistoryMessage {
            editUserMessage = handleEditUserMessage
        } else {
            editUserMessage = nil
        }
        return VStack(spacing: 0) {
            if presentation.loading { FlatProgressView("正在读取历史…").padding(8) }
            if let error = presentation.loadError {
                FeedbackBanner(text: error, warning: true)
                Button("重新读取") { Task { await workspace.refreshHistory(presentation.id) } }
                    .buttonStyle(FlatControlButtonStyle(treatment: .outlined)).padding(8)
            }
            if let issue = presentation.executionIssue {
                FeedbackBanner(text: issue, warning: true)
                if workspace.isHandoffCleanupPending(for: presentation.id) {
                    Button("重新读取") { Task { await workspace.refreshHistory(presentation.id) } }
                        .buttonStyle(FlatControlButtonStyle(treatment: .outlined)).padding(8)
                }
            }
            if !presentation.controller.subagents.isEmpty {
                SubagentPanel(controller: presentation.controller, openSavedChild: openSavedChild, savedToolOutput: { child, item in
                    guard let location = workspace.childToolLocation(for: item, child: child, in: presentation.id) else { return nil }
                    return { try await workspace.savedToolOutput(at: location) }
                })
                    .padding(.horizontal, ZivviSpacing.contentInset)
                    .padding(.vertical, ZivviSpacing.dialogItemGap)
            }
            TranscriptView(
                items: presentation.controller.transcript,
                frozenItems: presentation.frozenTranscript,
                frozenRows: presentation.frozenRows,
                activeHandoff: presentation.activeHandoffMarker,
                turnStarts: presentation.controller.transcriptTurnStarts,
                diagnosticSession: presentation.id.uuidString,
                historyLoading: presentation.loading,
                showsThinking: presentation.controller.connection == .connected &&
                    presentation.controller.phase == .running && !presentation.controller.isStopping,
                queue: presentation.controller.queue,
                queueIsKnown: presentation.controller.queueIsKnown,
                showsEmptyState: presentation.loadError == nil && presentation.executionIssue == nil,
                showingCachedHistory: presentation.controller.showingCachedHistory,
                composerClearance: 0,
                workspaceDirectory: workspace.workingDirectory(for: presentation.id).map { URL(fileURLWithPath: $0, isDirectory: true) },
                approvalProjectDirectory: reference.flatMap { session in
                    workspace.state.projects.first { $0.id == session.projectID }?.path
                },
                onOpenFile: onOpenFile,
                onOpenToolDiff: onOpenToolDiff,
                onOpenHandoffFile: onOpenHandoffFile,
                onEditUserMessage: editUserMessage,
                onPreviewImage: onPreviewImage,
                onSyncFullHistory: canSyncCachedHistory ? {
                    Task { await workspace.activate(presentation.id) }
                } : nil,
                onSwitchModel: { workspace.configurationRequest += 1 },
                onOpenConnectionSettings: connectionSettingsRuntimeID(agents: settings.acpAgents).map { id in
                    { openConnectionSettings(id) }
                },
                onSafeRetry: retryableModelPrompt.map { prompt in
                    { confirmModelRetry(prompt) }
                },
                savedToolOutput: { item in
                    guard let location = workspace.toolLocation(for: item, in: presentation.id) else { return nil }
                    return { try await workspace.savedToolOutput(at: location) }
                },
                includesToolResultItem: presentation.transcriptItemValidator,
                scrollState: transcriptScrollState
            ).id(presentation.id)
        }
    }

    private func buildComposerNotices() -> [ComposerNoticeItem] {
        var notices: [ComposerNoticeItem] = []
        let controller = presentation.controller

        // Priority 10: Pending approval / interactive requests blocking the task
        let pendingApprovals = controller.interactions.filter(\.isPermissionApproval)
        if !pendingApprovals.isEmpty, let presentInteraction {
            notices.append(ComposerNoticeItem(
                id: "pending-approval",
                priority: 10,
                severity: .warning,
                text: String(localized: "有 \(pendingApprovals.count) 项操作等待审批"),
                interaction: .actionableRow(hint: String(localized: "打开审批面板"), action: presentInteraction),
                accessibilityID: "composer-pending-approval"
            ))
        }

        // Priority 20: Approval timeout recovery
        if let recovery = workspace.approvalTimeoutRecovery(for: presentation.id) {
            notices.append(ComposerNoticeItem(
                id: "approval-timeout",
                priority: 20,
                severity: .warning,
                text: String(localized: "上一项操作因审批超时中断，点击继续任务"),
                interaction: .actionableRow(hint: String(localized: "确认继续任务"), action: { confirmApprovalTimeoutRecovery(recovery) }),
                accessibilityID: "composer-expired-interaction"
            ))
        }

        // Authentication keeps the user at the operation that requested it.
        if let target = loginTarget, workspace.isRuntimeAvailable(target.runtimeID) {
            let waitingForChoice = controller.interactions.first?.authenticationMethods.isEmpty == false
            if waitingForChoice || controller.failure?.kind == .authentication {
                let name = workspace.runtimeDisplayName(for: target.runtimeID)
                let action: () -> Void = {
                    if waitingForChoice { presentInteraction?() }
                    else { sessionLogin = target }
                }
                notices.append(ComposerNoticeItem(
                    id: "login-required", priority: 25, severity: .warning,
                    text: String(localized: "需要登录 \(name)"),
                    interaction: .withAction(label: String(localized: "登录…"), isBusy: false, action: action),
                    accessibilityID: "composer-login-agent"
                ))
            }
        }

        // Connection and execution failures also appear in the transcript when tied to a turn.
        if let failure = controller.failure, !controller.latestTurnHasFailure,
           failure.kind != .authentication || loginTarget.map({ workspace.isRuntimeAvailable($0.runtimeID) }) != true {
            let presentationModel = ExecutionErrorPresentation(failure: failure)
            if let runtimeID = connectionSettingsRuntimeID(agents: settings.acpAgents) {
                notices.append(ComposerNoticeItem(
                    id: "failure-auth-setup",
                    priority: 30,
                    severity: .error,
                    text: "\(presentationModel.title)：\(presentationModel.message)",
                    interaction: .withAction(label: String(localized: "打开连接设置"), isBusy: false) {
                        openConnectionSettings(runtimeID)
                    },
                    accessibilityID: "composer-failure-settings"
                ))
            } else if presentationModel.category == .quotaExceeded || presentationModel.category == .contextExceeded {
                notices.append(ComposerNoticeItem(
                    id: "failure-quota",
                    priority: 30,
                    severity: .error,
                    text: "\(presentationModel.title)：\(presentationModel.message)",
                    interaction: .withAction(label: String(localized: "切换模型"), isBusy: false) {
                        workspace.configurationRequest += 1
                    },
                    accessibilityID: "composer-failure-switch-model"
                ))
            } else if let prompt = retryableModelPrompt {
                notices.append(ComposerNoticeItem(
                    id: "failure-retry",
                    priority: 30,
                    severity: .error,
                    text: failure.detail,
                    interaction: .withAction(label: String(localized: "重试"), isBusy: false) {
                        confirmModelRetry(prompt)
                    },
                    accessibilityID: "retry-model-turn"
                ))
            } else {
                notices.append(ComposerNoticeItem(
                    id: "failure-info",
                    priority: 30,
                    severity: .error,
                    text: failure.detail,
                    interaction: .informational,
                    accessibilityID: "composer-failure-info"
                ))
            }
        } else if let message = presentation.executionError ?? historyEditError {
            notices.append(ComposerNoticeItem(
                id: "execution-error",
                priority: 32,
                severity: .error,
                text: message,
                interaction: .informational
            ))
        }

        // Priority 40: Tool failures in current turn
        let toolFailures = controller.recentToolFailures
        if !toolFailures.isEmpty {
            notices.append(ComposerNoticeItem(
                id: "tool-failures",
                priority: 40,
                severity: .warning,
                text: String(localized: "本轮有 \(toolFailures.count) 项工具调用失败，点击查看详情"),
                interaction: .actionableRow(hint: String(localized: "查看失败工具详情"), action: { presentToolFailures(toolFailures) }),
                dismiss: { controller.dismissToolFailures(toolFailures) },
                accessibilityID: "composer-failed-tool"
            ))
        }

        // Priority 50: Connecting / restoring progress
        if (isSubmitting || isDiscoveringACPControls) && controller.connection == .connecting {
            notices.append(ComposerNoticeItem(
                id: "connecting-progress",
                priority: 50,
                severity: .progress,
                text: reference?.runtimeSessionID != nil ? String(localized: "正在恢复会话…") : String(localized: "正在连接智能体…"),
                interaction: .informational
            ))
        }

        if let earlierHistoryNotice { notices.append(earlierHistoryNotice) }

        // Priority 60: Offline cached history
        if controller.showingCachedHistory && presentation.executionIssue == nil && !isCachedHistoryDismissed {
            if canSyncCachedHistory {
                notices.append(ComposerNoticeItem(
                    id: "cached-history",
                    priority: 60,
                    severity: .information,
                    text: String(localized: "当前处于离线状态，展示缓存内容。"),
                    interaction: .withAction(label: String(localized: "重新连接"), isBusy: controller.connection == .connecting) {
                        Task { await workspace.activate(presentation.id) }
                    },
                    dismiss: { isCachedHistoryDismissed = true },
                    accessibilityID: "composer-cached-history"
                ))
            } else {
                notices.append(ComposerNoticeItem(
                    id: "cached-history",
                    priority: 60,
                    severity: .information,
                    text: String(localized: "当前处于离线状态，展示缓存内容。"),
                    interaction: .informational,
                    dismiss: { isCachedHistoryDismissed = true },
                    accessibilityID: "composer-cached-history"
                ))
            }
        }

        // Priority 70: Task plan progress
        if controller.hasTaskPlans && !isPlanDismissed {
            let completed = controller.plan.count { $0.status == .completed }
            notices.append(ComposerNoticeItem(
                id: "task-plan",
                priority: 70,
                severity: .information,
                text: controller.identifiedPlans.isEmpty
                    ? String(localized: "任务计划 · 已完成 \(completed)/\(controller.plan.count)")
                    : String(localized: "任务计划"),
                interaction: .actionableRow(hint: String(localized: "查看任务计划"), action: { presentTaskPlan(controller) }),
                dismiss: { isPlanDismissed = true },
                accessibilityID: "composer-task-plan"
            ))
        }

        for notice in controller.liveNotices {
            let severity: ComposerNoticeSeverity = switch notice.severity {
            case "error": .error
            case "warning": .warning
            default: .information
            }
            notices.append(.init(id: notice.id.uuidString, priority: 75, severity: severity,
                                 text: [notice.title, notice.detail].compactMap { $0 }.joined(separator: "\n"),
                                 interaction: .informational, dismiss: { controller.dismissLiveNotice(notice.id) }))
        }

        // Priority 80: General notice
        if let notice = controller.noticeExcludingComposerPills {
            notices.append(ComposerNoticeItem(
                id: "general-notice",
                priority: 80,
                severity: .information,
                text: notice,
                interaction: .informational
            ))
        }

        return notices + taskNotices
    }

    private var earlierHistoryNotice: ComposerNoticeItem? {
        guard presentation.earlierHistoryAvailable, presentation.controller.connection == .disconnected else { return nil }
        return ComposerNoticeItem(
            id: "earlier-local-history", priority: 60, severity: .information,
            text: String(localized: "还有更早的本地历史"),
            interaction: .withAction(label: String(localized: "读取更早记录"), isBusy: presentation.loading) {
                Task { await workspace.readEarlierHistory(presentation.id) }
            }, accessibilityID: "composer-earlier-local-history"
        )
    }

    private func footerContent(viewportHeight: CGFloat, isStarter: Bool) -> some View {
        let maxNoticesHeight = max(84, floor(viewportHeight * 0.25))
        let maxEditorHeight = max(80, floor(viewportHeight * 0.30))
        return VStack(spacing: 0) {
            if isArchived {
                ComposerNoticesStack(
                    items: [
                        ComposerNoticeItem(
                            id: "archived",
                            priority: 0,
                            severity: .information,
                            text: String(localized: "此会话已归档。可在「设置 → 已归档」中取消归档。"),
                            interaction: .informational
                        )
                    ] + [earlierHistoryNotice].compactMap { $0 } + taskNotices,
                    maxHeight: maxNoticesHeight
                )
                .padding(.bottom, 10)
            } else {
                if !presentation.controller.extensionStatus.isEmpty {
                    ExtensionStatusView(controller: presentation.controller, viewportHeight: viewportHeight,
                                        expanded: $extensionStatusExpanded)
                }
                if let reference, !reference.submissions.isEmpty {
                    SubmissionReview(workspace: workspace, reference: reference)
                }
                if let pending = reference?.workContinuation, !pending.delivered, pending.submissionID == nil {
                    Button("审阅首次发送的任务上下文") {
                        continuationReview = .init(target: pending.materials.target, destination: .revise(pending))
                    }
                    .buttonStyle(FlatControlButtonStyle())
                    .sheet(item: $continuationReview) { route in
                        WorkContinuationView(workspace: workspace, route: route) { _ in }
                    }
                }
                ComposerNoticesStack(items: buildComposerNotices(), maxHeight: maxNoticesHeight)
                composer(isStarter: isStarter, maxEditorHeight: maxEditorHeight)
            }
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func composer(isStarter: Bool, maxEditorHeight: CGFloat = 180) -> some View {
        ComposerView(
            controller: presentation.controller,
            workspace: workspace,
            isViewedSessionActive: workspace.execution(for: presentation.id) != nil,
            sessionConfigurationDisabled: sessionConfigurationDisabled,
            model: currentModel,
            reference: reference,
            project: workspace.state.projects.first { $0.id == reference?.projectID },
            panelsBlocked: blocksComposerPanels,
            onPickFiles: addFiles,
            onSend: send,
            onStop: { Task { await workspace.stop(presentation.id) } },
            sendEnabled: canSend,
            focusSignal: workspace.inputFocusRequest,
            onInputFocused: autoConnectOnInputFocus,
            onFocusChanged: { isComposerFocused = $0 },
            canDiscoverACPControls: workspace.canActivateACPComposerControls(for: presentation.id),
            isDiscoveringACPControls: isDiscoveringACPControls,
            acpControlsError: presentation.executionError,
            onDiscoverACPControls: discoverACPControls,
            isStarter: isStarter,
            maxEditorHeight: maxEditorHeight,
            sendShortcut: settings.composerSendShortcut,
            pastedImagesDirectory: settings.pastedImagesDirectory,
            onPreviewImage: onPreviewImage,
            isSubmittingHandoff: presentation.isSubmittingHandoff,
            guidedHandoff: guidedHandoff, handoffPresentation: handoffPresentation,
            settings: settings
        )
        .disabled(reference?.remoteHistoryDeleted == true)
    }
}

struct SessionStarterTitle: View {
    var isIdlePaused = false

    var body: some View {
        WorkbenchBrandHero(title: BrandCopy.welcome, titleIdentifier: "session-starter-title",
                           mode: .alive(isPaused: isIdlePaused))
            .padding(.horizontal, WorkbenchReadingColumn.minimumGutter)
            .padding(.bottom, 28) // Composer adds 4 pt above its surface.
    }
}

struct WorkbenchBrandHero: View {
    let title: String
    let titleIdentifier: String
    let mode: BrandMotionView.Mode

    var body: some View {
        VStack(spacing: 14) {
            BrandMotionView(mode: mode, width: BrandMotionTiming.welcomeLogoWidth)
            Text(verbatim: title)
                .zivviFont(.hero, weight: .semibold)
                .foregroundStyle(ZivviTheme.primaryText)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(titleIdentifier)
        }
    }
}

struct SessionDetailLayout<Content: View, Footer: View>: View {
    let isStarter: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: (CGFloat) -> Footer

    var body: some View {
        GeometryReader { geometry in
            if isStarter {
                ScrollView {
                    VStack(spacing: 0) {
                        Spacer(minLength: max(24, geometry.size.height * 0.18))
                        content()
                        footer(geometry.size.height)
                            .frame(maxWidth: WorkbenchReadingColumn.maximumWidth)
                            .padding(.horizontal, WorkbenchReadingColumn.minimumGutter)
                        Spacer(minLength: 24)
                    }
                    .frame(minWidth: geometry.size.width, maxWidth: geometry.size.width, minHeight: geometry.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 0) {
                    content()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    footer(geometry.size.height)
                        .frame(maxWidth: WorkbenchReadingColumn.maximumWidth)
                        .padding(.horizontal, WorkbenchReadingColumn.minimumGutter)
                        .frame(maxWidth: .infinity)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }
}

private struct SessionArchivedBanner: View {
    let undoDisabled: Bool
    let undo: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("会话已归档").zivviFont(.callout)
            Spacer(minLength: 0)
            Button("撤销", action: undo)
                .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
                .disabled(undoDisabled)
                .accessibilityIdentifier("undo-session-archive")
            Button(action: dismiss) {
                IconButtonLabel(systemName: "xmark")
            }
            .buttonStyle(FlatControlButtonStyle(inset: false))
            .accessibilityLabel("关闭提示")
        }
        .padding(ZivviSpacing.contentInset)
        .flatSurface(ZivviTheme.mutedSurface, radius: 10)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

struct ActiveRunBanner: View {
    let workspace: WorkspaceController
    let sessionID: UUID
    let selectSession: () -> Void
    let presentInteraction: () -> Void

    private func statusText(for active: SessionController, request: RuntimeInteraction?) -> LocalizedStringKey {
        switch active.connection {
        case .disconnected: return "连接已结束"
        case .connecting: return "正在连接"
        case .closing: return "正在清理进程"
        case .blocked: return "进程待核实"
        case .connected:
            if active.phase != .uncertain, let request {
                return request.isPermissionApproval ? "等待审批" : "等待回复"
            }
            switch active.phase {
            case .idle: return "已连接"
            case .running: return "后台运行中"
            case .waitingInput: return "等待扩展回复"
            case .retrying: return "正在重试"
            case .compacting: return "正在压缩上下文"
            case .stopping: return "正在停止"
            case .uncertain: return "结果待核实"
            }
        }
    }

    private var executingName: String? {
        guard let session = workspace.state.sessions.first(where: { $0.id == sessionID }) else { return nil }
        guard session.projectID != workspace.selected?.projectID,
              let project = workspace.state.projects.first(where: { $0.id == session.projectID }) else { return session.displayTitle }
        return "\(project.displayName) / \(session.displayTitle)"
    }

    static func remainingSeconds(until expiresAt: Date, relativeTo now: Date) -> Int {
        let interval = expiresAt.timeIntervalSince(now)
        guard interval.isFinite, interval > 0 else { return 0 }
        let rounded = interval.rounded(.up)
        return rounded >= Double(Int.max) ? Int.max : Int(rounded)
    }

    static func remainingFraction(from createdAt: Date, until expiresAt: Date, relativeTo now: Date) -> Double {
        let total = expiresAt.timeIntervalSince(createdAt)
        guard total.isFinite, total > 0 else { return 0 }
        let remaining = expiresAt.timeIntervalSince(now)
        guard remaining.isFinite, remaining > 0 else { return 0 }
        return min(1, max(0, remaining / total))
    }

    var body: some View {
        if let active = workspace.execution(for: sessionID) {
            let request = active.phase == .stopping ? nil : active.interactions.first
            let needsRecovery = active.connection == .blocked || active.phase == .uncertain
            let needsAttention = request != nil || needsRecovery || active.phase == .waitingInput
            let isRunning = active.connection == .connected && active.phase == .running
            if let request {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    bannerContent(active: active, request: request, needsAttention: needsAttention,
                                  isRunning: isRunning, now: context.date)
                }
            } else {
                bannerContent(active: active, request: nil, needsAttention: needsAttention,
                              isRunning: isRunning, now: .now)
            }
        }
    }

    private func bannerContent(active: SessionController, request: RuntimeInteraction?,
                               needsAttention: Bool, isRunning: Bool, now: Date) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if isRunning && workspace.executionIDs.count > 1 {
                    BrandMotionView(mode: .flow(isActive: true), width: 18)
                } else {
                    Circle()
                        .fill(needsAttention ? ZivviTheme.warningText : (isRunning ? ZivviTheme.runningText : Color.secondary))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
                Text(statusText(for: active, request: request))
                    .fontWeight(.medium)
                    .foregroundStyle(needsAttention ? ZivviTheme.warningText : Color.secondary)
                    .fixedSize()
                    .accessibilityIdentifier("active-run-status")
                Button(action: selectSession) {
                    HStack(spacing: 4) {
                        if let executingName {
                            Text(executingName).lineLimit(1)
                        } else {
                            Text("返回执行会话")
                        }
                        LightningIconView(.arrowUpRight, size: 12)
                    }
                }
                .help(Text(executingName ?? String(localized: "返回执行会话")))
                .accessibilityHint("返回执行会话")
                .accessibilityIdentifier("open-background-session")
                Spacer(minLength: 4)
                if let request {
                    let approvalCount = active.interactions.count(where: \.isPermissionApproval)
                    let seconds = Self.remainingSeconds(until: request.expiresAt, relativeTo: now)
                    Button(action: presentInteraction) {
                        HStack(spacing: 4) {
                            if approvalCount > 1 {
                                Text("去处理（\(approvalCount)）")
                            } else {
                                Text("去处理")
                            }
                            Text(verbatim: "\(seconds)s")
                                .monospacedDigit()
                        }
                    }
                    .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                    .fixedSize()
                    .accessibilityIdentifier("handle-background-interaction")
                }
            }
            .buttonStyle(FlatControlButtonStyle())
            .controlSize(.small)
            .zivviFont(.caption)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            ZivviDivider()
        }
        .background(alignment: .leading) {
            if needsAttention {
                if let request {
                    let fraction = Self.remainingFraction(from: request.createdAt, until: request.expiresAt, relativeTo: now)
                    GeometryReader { proxy in
                        Rectangle()
                            .fill(ZivviTheme.warningSurface)
                            .frame(width: proxy.size.width * fraction, height: proxy.size.height)
                            .animation(.linear(duration: 1), value: fraction)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("审批剩余时间进度")
                            .accessibilityValue(Text(verbatim: "\(Int((fraction * 100).rounded()))%"))
                            .accessibilityIdentifier("active-run-progress")
                    }
                } else {
                    ZivviTheme.warningSurface
                }
            }
        }
    }
}

struct SubmissionReview: View {
    let workspace: WorkspaceController
    let reference: SessionReference
    var unresolved: [SubmissionRecord] { reference.submissions.filter { $0.delivery == .unknown } }
    @State private var expanded = false

    var body: some View {
        if !unresolved.isEmpty {
            let reviewingHandoff = unresolved.contains { reference.isPendingHandoffSubmission($0.id) }
            VStack(alignment: .leading, spacing: 2) {
                if reviewingHandoff {
                    SessionTransitionRow(title: String(localized: "送达待核实"), detail: String(localized: "核对送达"),
                                         color: ZivviTheme.warningText, expanded: expanded) { expanded.toggle() }
                        .accessibilityIdentifier("composer-handoff-review")
                    if expanded { reviewItems }
                } else {
                    DisclosureGroup(isExpanded: $expanded) {
                        reviewItems
                    } label: {
                        Text("发送状态待核实（\(unresolved.count)）")
                            .foregroundStyle(ZivviTheme.warningText)
                    }
                    .disclosureGroupStyle(FlatDisclosureStyle())
                    .padding(8).flatSurface(ZivviTheme.mutedSurface, radius: 9)
                }
            }
            .buttonStyle(FlatControlButtonStyle(treatment: .outlined)).zivviFont(.caption)
            .foregroundStyle(ZivviTheme.warningText)
            .padding(.horizontal, 24).padding(.vertical, 4)
            .onChange(of: reference.id) { expanded = false }
        }
    }

    private var reviewItems: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(unresolved) { submission in
                VStack(alignment: .leading, spacing: 6) {
                    Text(submission.acknowledged ? "运行时曾接受该输入；完成情况未核实。" : "可能已发送，也可能尚未发送。")
                    if !submission.text.isEmpty { Text(submission.text).lineLimit(4).textSelection(.enabled) }
                    if let files = submission.files { Text(files.map(\.lastPathComponent).joined(separator: String(localized: "、"))).lineLimit(2) }
                    Text("关联标识：\(submission.id.uuidString)").zivviFont(.caption2)
                    if reference.isPendingHandoffSubmission(submission.id) {
                        Button("确认交接已送达") { Task { await workspace.confirmHandoffDelivery(submission.id, in: reference.id) } }
                            .disabled(workspace.isOperating(on: reference.id) || workspace.storageError != nil)
                        if submission.needsReview {
                            Button("确认未送达") { Task { await workspace.reviewSubmission(submission.id, in: reference.id) } }
                        } else {
                            Button("放回草稿") { Task { await workspace.restoreReviewedSubmission(submission.id, in: reference.id) } }
                                .disabled(workspace.isOperating(on: reference.id) || workspace.storageError != nil)
                        }
                    } else if submission.needsReview {
                        Button("已核对，解除发送限制") { Task { await workspace.reviewSubmission(submission.id, in: reference.id) } }
                    } else if !reference.isFirstHandoffSubmission(submission.id) {
                        Button("放回草稿") { Task { await workspace.restoreReviewedSubmission(submission.id, in: reference.id) } }
                            .disabled(workspace.isOperating(on: reference.id) || workspace.storageError != nil)
                    }
                }.padding(6)
            }
        }
    }
}

/// Non-hit-testing overlay that highlights the native NavigationSplitView divider on hover and drag.
private struct SidebarDividerHighlight: NSViewRepresentable {
    let isEnabled: Bool

    func makeNSView(context: Context) -> HighlightView {
        let view = HighlightView()
        view.setEnabled(isEnabled)
        return view
    }

    func updateNSView(_ nsView: HighlightView, context: Context) {
        nsView.setEnabled(isEnabled)
    }

    static func dismantleNSView(_ nsView: HighlightView, coordinator: ()) {
        nsView.teardown()
    }

    final class HighlightView: NSView {
        private let bar = NSView()
        private weak var splitView: NSSplitView?
        private var splitObserver: NSObjectProtocol?
        private var resignKeyObserver: NSObjectProtocol?
        private var mouseMonitor: Any?
        private var trackingArea: NSTrackingArea?
        private var trackingRect: NSRect = .zero
        private var currentDividerX: CGFloat?
        private var isEnabled = true
        private var isHovering = false
        private var isDragging = false
        private var renderedVisible = false
        private var renderedDragging = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            bar.wantsLayer = true
            bar.alphaValue = 0
            addSubview(bar)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        func setEnabled(_ enabled: Bool) {
            guard isEnabled != enabled else { return }
            isEnabled = enabled
            if !enabled {
                isHovering = false
                isDragging = false
            }
            syncGeometryAndBar()
        }

        func teardown() {
            if let splitObserver {
                NotificationCenter.default.removeObserver(splitObserver)
                self.splitObserver = nil
            }
            if let resignKeyObserver {
                NotificationCenter.default.removeObserver(resignKeyObserver)
                self.resignKeyObserver = nil
            }
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
            if let trackingArea {
                removeTrackingArea(trackingArea)
                self.trackingArea = nil
                trackingRect = .zero
            }
            splitView = nil
            isHovering = false
            isDragging = false
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            teardown()
            guard let window else {
                updateBar()
                return
            }
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isHovering = false
                    self.isDragging = false
                    self.updateBar()
                }
            }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleMouseMonitorEvent(event)
                }
                return event
            }
            resolveSplitView()
            Task { @MainActor [weak self] in
                self?.resolveSplitView()
            }
        }

        override func layout() {
            super.layout()
            if splitView == nil { resolveSplitView() }
            syncGeometryAndBar()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateBar(forceColorRefresh: true)
        }

        override func mouseEntered(with event: NSEvent) {
            updateHover(for: event.locationInWindow)
        }

        override func mouseMoved(with event: NSEvent) {
            updateHover(for: event.locationInWindow)
        }

        override func mouseExited(with event: NSEvent) {
            guard !isDragging else { return }
            if isHovering {
                isHovering = false
                updateBar()
            }
        }

        private func handleMouseMonitorEvent(_ event: NSEvent) {
            guard event.window === window else { return }
            if event.type == .leftMouseDown {
                if isEnabled, isHovering || isPointerOverDivider(windowPoint: event.locationInWindow) {
                    isHovering = true
                    isDragging = true
                    updateBar()
                    // NSSplitView runs a synchronous modal tracking loop inside mouseDown;
                    // reconcile on the next runloop turn in case it consumed mouseUp directly.
                    DispatchQueue.main.async { [weak self] in
                        self?.reconcileDragEndIfNeeded()
                    }
                }
            } else if event.type == .leftMouseUp, isDragging {
                endDragging()
            }
        }

        private func reconcileDragEndIfNeeded() {
            guard isDragging else { return }
            if (NSEvent.pressedMouseButtons & 1) == 0 {
                endDragging()
            }
        }

        private func endDragging() {
            isDragging = false
            if let window {
                isHovering = isPointerOverDivider(windowPoint: window.mouseLocationOutsideOfEventStream)
            } else {
                isHovering = false
            }
            updateBar()
        }

        private func resolveSplitView() {
            guard let contentView = window?.contentView,
                  let found = Self.findSplitView(in: contentView) else { return }
            if splitView !== found {
                if let splitObserver { NotificationCenter.default.removeObserver(splitObserver) }
                splitView = found
                splitObserver = NotificationCenter.default.addObserver(
                    forName: NSSplitView.didResizeSubviewsNotification,
                    object: found,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.syncGeometryAndBar()
                    }
                }
            }
            syncGeometryAndBar()
        }

        private static func findSplitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.delegate is NSSplitViewController {
                return split
            }
            for subview in view.subviews {
                if let found = findSplitView(in: subview) { return found }
            }
            return nil
        }

        private func dividerPosition() -> (x: CGFloat, topY: CGFloat)? {
            guard isEnabled, let window, let splitView,
                  let controller = splitView.delegate as? NSSplitViewController,
                  let sidebarItem = controller.splitViewItems.first(where: { $0.behavior == .sidebar }),
                  !sidebarItem.isCollapsed else { return nil }
            let sidebarView = sidebarItem.viewController.view
            guard sidebarView.bounds.width > 0 else { return nil }
            let x = convert(NSPoint(x: sidebarView.bounds.maxX, y: 0), from: sidebarView).x
            let topY = min(bounds.height, max(0, convert(window.contentLayoutRect, from: nil).maxY))
            guard topY > 0 else { return nil }
            return (x, topY)
        }

        private func syncGeometryAndBar() {
            guard let pos = dividerPosition() else {
                currentDividerX = nil
                isHovering = false
                isDragging = false
                updateTrackingArea(rect: .zero)
                updateBar()
                return
            }
            currentDividerX = pos.x
            let width = ResizeDividerStyle.activeWidth
            bar.frame = NSRect(x: pos.x - width / 2, y: 0, width: width, height: pos.topY)
            let hitWidth = ResizeDividerStyle.hitWidth
            updateTrackingArea(rect: NSRect(x: pos.x - hitWidth / 2, y: 0, width: hitWidth, height: pos.topY))
            updateBar()
        }

        private func updateTrackingArea(rect: NSRect) {
            guard trackingRect != rect else { return }
            if let trackingArea {
                removeTrackingArea(trackingArea)
                self.trackingArea = nil
            }
            trackingRect = rect
            guard !rect.isEmpty else { return }
            let area = NSTrackingArea(rect: rect,
                                      options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
                                      owner: self,
                                      userInfo: nil)
            addTrackingArea(area)
            trackingArea = area
        }

        private func updateHover(for windowPoint: NSPoint) {
            let hovered = isPointerOverDivider(windowPoint: windowPoint)
            if isHovering != hovered {
                isHovering = hovered
                updateBar()
            }
        }

        private func isPointerOverDivider(windowPoint: NSPoint) -> Bool {
            guard isEnabled, let splitView, let pos = dividerPosition() else { return false }
            let pointInSelf = convert(windowPoint, from: nil)
            guard pointInSelf.y >= 0, pointInSelf.y <= pos.topY else { return false }
            if let superview = splitView.superview {
                let pointInSuper = superview.convert(windowPoint, from: nil)
                return splitView.hitTest(pointInSuper) === splitView
            }
            return abs(pointInSelf.x - pos.x) <= 2.5
        }

        private func updateBar(forceColorRefresh: Bool = false) {
            let visible = isEnabled && currentDividerX != nil && (isHovering || isDragging)
            let dragging = visible && isDragging
            if forceColorRefresh || visible != renderedVisible || dragging != renderedDragging {
                let color = ResizeDividerStyle.color(hovering: visible, dragging: dragging)
                var resolved: CGColor?
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    resolved = NSColor(color).cgColor
                }
                bar.layer?.backgroundColor = resolved
            }
            guard visible != renderedVisible || dragging != renderedDragging else { return }
            renderedVisible = visible
            renderedDragging = dragging
            NSAnimationContext.runAnimationGroup { context in
                context.duration = dragging || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : ResizeDividerStyle.animationDuration
                bar.animator().alphaValue = visible ? 1 : 0
            }
        }
    }
}

struct SessionDetailClickMonitor: NSViewRepresentable {
    let active: Bool
    let excludedTrailingWidth: CGFloat
    let onClick: @MainActor () -> Void

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.update(active: active, excludedTrailingWidth: excludedTrailingWidth, onClick: onClick)
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        view.teardown()
    }

    final class Anchor: NSView {
        private var active = false
        private var excludedTrailingWidth: CGFloat = 0
        private var onClick: (@MainActor () -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { teardown() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncMonitor()
        }

        func update(active: Bool, excludedTrailingWidth: CGFloat, onClick: @escaping @MainActor () -> Void) {
            self.active = active
            self.excludedTrailingWidth = excludedTrailingWidth
            self.onClick = onClick
            syncMonitor()
        }

        private func syncMonitor() {
            guard active, window != nil else {
                teardown()
                return
            }
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                MainActor.assumeIsolated { self?.handleMouseDown(event) }
                return event
            }
        }

        func handleMouseDown(_ event: NSEvent) {
            guard active, let window, event.window === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return }
            if excludedTrailingWidth > 0, point.x >= bounds.maxX - excludedTrailingWidth {
                return
            }
            onClick?()
        }

        func teardown() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
