import SwiftUI

struct WorkspaceHomeView: View {
    let hasProjects: Bool
    let hasSearchableSessions: Bool
    let projectActionsEnabled: Bool
    let newSession: () -> Void
    let openProject: () -> Void
    let findSession: () -> Void

    private enum Action: Hashable {
        case primary, openProject, findSession
    }

    @FocusState private var focusedAction: Action?

    var body: some View {
        VStack(spacing: ZivviSpacing.messageGroup) {
            WorkbenchBrandHero(title: BrandCopy.workspaceHome, titleIdentifier: "workspace-home-title",
                               mode: .staticMaster)

            VStack(spacing: ZivviSpacing.dialogSectionGap) {
                Button(hasProjects ? LocalizedStringKey("新建会话") : LocalizedStringKey("打开项目…"),
                       action: hasProjects ? newSession : openProject)
                    .zivviFont(.callout, weight: .semibold)
                    .buttonStyle(FlatControlButtonStyle(treatment: .brandProminent,
                                                        hasKeyboardFocus: focusedAction == .primary,
                                                        height: 36, minimumWidth: 112))
                    .focused($focusedAction, equals: .primary)
                    .disabled(!projectActionsEnabled)
                    .accessibilityIdentifier("workspace-home-primary")

                if hasProjects || hasSearchableSessions {
                    HStack(spacing: ZivviSpacing.dialogItemGap) {
                        if hasProjects {
                            Button("打开项目…", action: openProject)
                                .buttonStyle(secondaryStyle(for: .openProject))
                                .focused($focusedAction, equals: .openProject)
                                .disabled(!projectActionsEnabled)
                                .accessibilityIdentifier("workspace-home-open-project")
                        }
                        if hasSearchableSessions {
                            Button("查找会话", action: findSession)
                                .buttonStyle(secondaryStyle(for: .findSession))
                                .focused($focusedAction, equals: .findSession)
                                .accessibilityIdentifier("workspace-home-find-session")
                        }
                    }
                    .zivviFont(.callout)
                }
            }
        }
        .padding(.horizontal, WorkbenchReadingColumn.minimumGutter)
        .padding(.bottom, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func secondaryStyle(for action: Action) -> FlatControlButtonStyle {
        FlatControlButtonStyle(hasKeyboardFocus: focusedAction == action,
                               restingForegroundColor: ZivviTheme.secondaryText)
    }
}
