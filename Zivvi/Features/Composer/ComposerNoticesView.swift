import SwiftUI
import OrchestrationCore

/// Two independent classification dimensions for Composer Notices (Workbench 2.0 Section 13):
/// 1) Status semantics (Information / Progress / Warning / Error)
/// 2) Interaction shape (Informational / ActionableRow / NoticeWithAction)
enum ComposerNoticeSeverity: Int, Comparable {
    case error = 0
    case warning = 1
    case progress = 2
    case information = 3

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var systemImage: String {
        switch self {
        case .error: "exclamationmark.circle.fill"
        case .warning: "exclamationmark.triangle"
        case .progress: "arrow.triangle.2.circlepath"
        case .information: "info.circle"
        }
    }

    var iconColor: Color {
        switch self {
        case .error: ZivviTheme.errorText
        case .warning: ZivviTheme.warningText
        case .progress: ZivviTheme.secondaryText
        case .information: ZivviTheme.secondaryText
        }
    }
}

struct ComposerNoticeItem: Identifiable {
    enum Interaction {
        /// Pure display: no background, no chevron, not focusable as a button.
        case informational
        case choices([(id: String, title: String, select: () -> Void)])
        /// Entire row is clickable: subtle neutral surface + always-visible trailing chevron.
        case actionableRow(hint: String, action: () -> Void)
        /// Display notice with an explicit trailing button (prevents accidental triggers).
        case withAction(label: String, isBusy: Bool, action: () -> Void)
    }

    let id: String
    let priority: Int
    let severity: ComposerNoticeSeverity
    let text: String
    let interaction: Interaction
    var dismiss: (() -> Void)? = nil
    var accessibilityID: String? = nil
    var inspectSource: (() -> Void)? = nil
}

/// Vertical stack of Composer Notices participating in normal flow directly above ComposerView.
/// Never overlays transcript content; collapses to zero height when empty.
extension ComposerNoticeItem {
    @MainActor static func taskRelations(_ relations: [TaskDashboardModel.Relation],
                                         guidanceOptions: [TaskDashboardModel.Relation] = [],
                                         chooseGuidance: ((WorkContext) -> Void)? = nil,
                                         select: @escaping (WorkContext) -> Void) -> [Self] {
        if relations.count > 1 {
            let title = relations.first { $0.current }.map { String(localized: "当前工作 · \($0.label)") }
                ?? String(localized: "关联任务与阶段 · \(relations.count)")
            var options = relations.map { relation in
                (id: "\(relation.id.taskID)/\(relation.id.phaseID?.uuidString ?? "")", title: relation.label, select: { select(relation.id) })
            }
            if let chooseGuidance {
                options += guidanceOptions.map { relation in
                    (id: "guide-\(relation.id.taskID)/\(relation.id.phaseID?.uuidString ?? "")",
                     title: String(localized: "显示工作建议 · \(relation.label)"), select: { chooseGuidance(relation.id) })
                }
            }
            return [.init(id: "work-relations", priority: 90, severity: .information, text: title, interaction: .choices(options))]
        }
        return relations.map { relation in
            ComposerNoticeItem(id: "work-\(relation.id.taskID)-\(relation.id.phaseID?.uuidString ?? "")",
                               priority: relation.current ? 90 : 95, severity: .information,
                               text: relation.current ? String(localized: "当前工作 · \(relation.label)") : String(localized: "关联任务 · \(relation.label)"),
                               interaction: .actionableRow(hint: String(localized: "打开任务"), action: { select(relation.id) }))
        }
    }
}

struct ComposerNoticesStack: View {
    let items: [ComposerNoticeItem]
    let maxHeight: CGFloat

    var body: some View {
        if !items.isEmpty {
            let sorted = Self.visibleItems(items, maxHeight: maxHeight)
            Group {
                if sorted.count > 1 && CGFloat(sorted.count) * 33 > maxHeight {
                    VStack(alignment: .leading, spacing: 4) {
                        ComposerNoticeRow(item: sorted[0])
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(sorted.dropFirst()) { item in ComposerNoticeRow(item: item) }
                            }
                        }.frame(maxHeight: max(24, maxHeight - 36))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(sorted) { item in ComposerNoticeRow(item: item) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 6)
            .accessibilityIdentifier("composer-notices-stack")
        }
    }

    static func visibleItems(_ items: [ComposerNoticeItem], maxHeight: CGFloat) -> [ComposerNoticeItem] {
        let sorted = items.sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                return lhs.severity < rhs.severity
            }
        if maxHeight < 106, CGFloat(sorted.count) * 33 > maxHeight {
            return sorted.filter { $0.accessibilityID != "work-guidance" }
        }
        return sorted
    }
}

private struct ComposerNoticeRow: View {
    let item: ComposerNoticeItem
    @State private var isHovered = false

    var body: some View {
        switch item.interaction {
        case .choices(let options):
            Menu {
                ForEach(options, id: \.id) { option in Button(option.title, action: option.select) }
            } label: {
                Label(item.text, systemImage: "checklist").lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .zivviFont(.caption)
            .accessibilityIdentifier(item.accessibilityID ?? "notice-\(item.id)")
        case .informational:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                leadingIcon
                Text(verbatim: item.text)
                    .zivviFont(.caption)
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                sourceButton
                if let dismiss = item.dismiss {
                    dismissButton(action: dismiss)
                }
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 24)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(item.accessibilityID ?? "notice-\(item.id)")

        case .actionableRow(let hint, let action):
            HStack(spacing: 6) {
                Button(action: action) {
                    HStack(alignment: .center, spacing: 6) {
                        leadingIcon
                        Text(verbatim: item.text)
                            .zivviFont(.caption, weight: .medium)
                            .foregroundStyle(ZivviTheme.primaryText)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        LightningIconView(.chevronRight, size: 12)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(minHeight: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(hint)
                .accessibilityIdentifier(item.accessibilityID ?? "notice-\(item.id)")

                if let dismiss = item.dismiss {
                    dismissButton(action: dismiss)
                        .padding(.trailing, 4)
                }
            }
            .background(
                isHovered ? ZivviTheme.controlHover : ZivviTheme.mutedSurface,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .onHover { isHovered = $0 }

        case .withAction(let label, let isBusy, let action):
            HStack(alignment: .center, spacing: 8) {
                leadingIcon
                Text(verbatim: item.text)
                    .zivviFont(.caption)
                    .foregroundStyle(textColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: action) {
                    HStack(spacing: 4) {
                        if isBusy { FlatProgressView().controlSize(.mini) }
                        Text(verbatim: label)
                            .zivviFont(.caption2, weight: .medium)
                    }
                }
                .buttonStyle(FlatControlButtonStyle(treatment: .outlined, height: 24))
                .disabled(isBusy)
                .fixedSize()
                sourceButton
                if let dismiss = item.dismiss {
                    dismissButton(action: dismiss)
                }
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 28)
            .accessibilityIdentifier(item.accessibilityID ?? "notice-\(item.id)")
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if item.severity == .progress {
            FlatProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        } else {
            LightningIconView(systemName: item.severity.systemImage, size: 14)
                .frame(width: 14, alignment: .center)
        }
    }

    private var textColor: Color {
        switch item.severity {
        case .error: ZivviTheme.errorText
        case .warning: ZivviTheme.primaryText
        case .progress, .information: ZivviTheme.secondaryText
        }
    }

    @ViewBuilder private var sourceButton: some View {
        if let inspect = item.inspectSource {
            Button(action: inspect) {
                LightningIconView(.magnifyingglass, size: 13).frame(width: 22, height: 22)
            }
            .buttonStyle(FlatControlButtonStyle(inset: false, cornerRadius: 4))
            .help("查看方案来源")
            .accessibilityLabel("查看方案来源")
        }
    }

    private func dismissButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LightningIconView(.xmark, size: 11)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(FlatControlButtonStyle(inset: false, cornerRadius: 4))
        .help("关闭提示")
        .accessibilityLabel("关闭提示")
    }
}
