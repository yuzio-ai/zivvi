import SwiftUI
import AppKit
import OrchestrationCore

@main struct ZivviApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var projectFiles = ProjectFilesControls()
    @State private var openSettingsRequest = 0
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    private var workspace: WorkspaceController? { delegate.workspace }
    private var settings: AppSettings { delegate.settings }
    private var isLoadingWorkbench: Bool {
        !delegate.isHostingUnitTests && workspace == nil && delegate.startupError == nil
    }

    var body: some Scene {
        Window("Zivvi", id: "main") {
            VStack {
                if delegate.isHostingUnitTests { EmptyView() }
                else if let workspace {
                    WorkbenchView(workspace: workspace, settings: settings, quitRequest: delegate.quitRequest,
                                  openSettingsRequest: openSettingsRequest, terminate: delegate.requestTermination,
                                  sidebarVisibility: $sidebarVisibility, projectFiles: projectFiles,
                                  tabsModel: delegate.tabsModel)
                }
                else if let startupError = delegate.startupError {
                    FlatEmptyState("工作台无法打开", systemImage: "exclamationmark.triangle",
                                   description: Text(startupError))
                }
            }
            .frame(minWidth: 860, maxWidth: .infinity, minHeight: 620, maxHeight: .infinity)
            .background(ZivviTheme.pageBackground.ignoresSafeArea())
            .overlay { WorkbenchStartupOverlay(isLoading: isLoadingWorkbench) }
            .background {
                WorkbenchWindowAttachment(delegate: delegate)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                Button("") {
                    settings.interfaceFontSize = settings.interfaceFontSize.increased()
                }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(!settings.interfaceFontSize.canIncrease)
                .opacity(0)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay(alignment: .top) {
                if delegate.showsQuitShortcutHint {
                    Text("按住 ⌘Q，或再按一次退出")
                        .zivviFont(.callout, weight: .semibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(Color(white: 0.13), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.18)) }
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                        .padding(.top, 28)
                        .allowsHitTesting(false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                delegate.cancelQuitShortcut()
            }
            .zivviTypography(settings.interfaceFontSize)
            .preferredColorScheme(settings.diagnosticAppearance)
        }
        .defaultSize(width: settings.diagnosticWindowWidth ?? 1120, height: 780)
        .commands {
            CommandGroup(after: .sidebar) {
                Button(sidebarVisibility == .detailOnly ? "显示侧栏" : "隐藏侧栏") {
                    sidebarVisibility = sidebarVisibility == .detailOnly ? .all : .detailOnly
                }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(workspace == nil)
                Button(projectFiles.isOpen ? "隐藏编辑区" : "显示编辑区") {
                    projectFiles.toggle()
                }
                .keyboardShortcut("b", modifiers: [.option, .command])
                .disabled(workspace == nil || projectFiles.blocked)
                Divider()
                Button("放大字体") {
                    settings.interfaceFontSize = settings.interfaceFontSize.increased()
                }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(!settings.interfaceFontSize.canIncrease)
                Button("缩小字体") {
                    settings.interfaceFontSize = settings.interfaceFontSize.decreased()
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!settings.interfaceFontSize.canDecrease)
                Button("恢复默认字体大小") {
                    settings.interfaceFontSize = .standard
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(settings.interfaceFontSize == .standard)
            }
            CommandGroup(after: .windowSize) {
                Button("切换工作台全屏") { delegate.toggleWorkbenchFullScreen() }
                    .keyboardShortcut("f", modifiers: [.control, .command])
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { openSettingsRequest += 1 }
                    .keyboardShortcut(",", modifiers: .command)
                    .disabled(workspace == nil)
            }
            CommandGroup(replacing: .appTermination) {
                Button("退出 Zivvi", action: delegate.quitFromMenu)
                    .keyboardShortcut("q")
            }
            CommandGroup(replacing: .newItem) {
                Button("打开项目…") {
                    workspace?.openProjectRequest += 1
                }.keyboardShortcut("o").disabled(workspace?.canManageProjects != true)
                Button("新建会话") {
                    workspace?.newSessionRequest += 1
                }.keyboardShortcut("n").disabled(workspace?.canManageProjects != true)
            }
            CommandMenu("会话") {
                Button("聚焦任务输入") { workspace?.focusInput() }.keyboardShortcut("l").disabled(workspace?.viewed == nil || delegate.tabsModel.activeDestination == .tasks)
                if let workspace, workspace.executionIDs.count == 1, let id = workspace.executionIDs.first {
                    Button("返回执行会话") { delegate.tabsModel.reveal(id, in: workspace) }
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                } else if let workspace, !workspace.executionIDs.isEmpty {
                    Menu("执行会话") {
                        ForEach(workspace.executionIDs, id: \.self) { id in
                            if let session = workspace.state.sessions.first(where: { $0.id == id }) {
                                Button(session.displayTitle) { delegate.tabsModel.reveal(id, in: workspace) }
                            }
                        }
                    }
                }
                Button("智能体与模型…") { workspace?.configurationRequest += 1 }
                    .keyboardShortcut("m", modifiers: [.command, .shift]).disabled(delegate.tabsModel.activeDestination == .tasks || workspace?.selected == nil || workspace?.viewed.map { workspace?.isOperating(on: $0.id) == true } == true)
                Button("查看 / 关闭会话用量") { if let workspace { delegate.tabsModel.toggleStatistics(in: workspace) } }
                    .keyboardShortcut("u", modifiers: [.command, .shift]).disabled(workspace?.selected == nil)
                Divider()
                let selectedID = workspace?.selected?.id
                Button("停止当前执行") {
                    if let workspace, let selectedID {
                        Task { await workspace.stop(selectedID) }
                    }
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(delegate.tabsModel.activeDestination == .tasks || selectedID.map { workspace?.canStop($0) == true } != true)
            }
        }
    }
}

private struct WorkbenchStartupOverlay: View {
    let isLoading: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var launchStart: Date?
    @State private var showsConvergence = false
    @State private var hasSettledConvergence = false

    private var isVisible: Bool {
        isLoading || showsConvergence
    }

    var body: some View {
        ZStack {
            if isVisible {
                VStack(spacing: 16) {
                    if let launchStart, !hasSettledConvergence {
                        BrandMotionView(mode: .convergence(startedAt: launchStart), width: 148)
                    } else {
                        BrandMark(width: 148)
                    }
                    if isLoading && hasSettledConvergence {
                        FlatProgressView("正在读取本地工作台…")
                            .zivviFont(.callout)
                            .foregroundStyle(ZivviTheme.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ZivviTheme.pageBackground.ignoresSafeArea())
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isVisible)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            guard BrandTurnMotionTracker.shared.consumeColdLaunch() else { return }
            if reduceMotion {
                hasSettledConvergence = true
                if isLoading {
                    showsConvergence = true
                    try? await Task.sleep(for: .milliseconds(160))
                    showsConvergence = false
                }
                return
            }
            launchStart = .now
            showsConvergence = true
            try? await Task.sleep(for: .milliseconds(Int(BrandMotionTiming.launchDuration * 1000)))
            hasSettledConvergence = true
            showsConvergence = false
        }
    }
}

private struct WorkbenchWindowAttachment: NSViewRepresentable {
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> AttachmentView {
        let view = AttachmentView()
        view.appDelegate = delegate
        return view
    }

    func updateNSView(_ nsView: AttachmentView, context: Context) {
        delegate.reopenWorkbenchWindow = { [openWindow] in openWindow(id: "main") }
    }

    final class AttachmentView: NSView {
        weak var appDelegate: AppDelegate?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { appDelegate?.attachWorkbenchWindow(window) }
        }
    }
}
