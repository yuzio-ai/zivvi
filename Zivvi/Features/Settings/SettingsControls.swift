import SwiftUI

extension EnvironmentValues {
    @Entry var settingsCompactRows = false
}

struct SettingsControlRow<Title: View, Control: View>: View {
    @ViewBuilder let title: () -> Title
    @ViewBuilder let control: () -> Control
    @Environment(\.settingsCompactRows) private var compact

    var body: some View {
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            title().frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
    }
}

struct SettingsGroup<Content: View>: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey?
    @ViewBuilder let content: () -> Content

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.detail = detail
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                Text(title).zivviFont(.headline).accessibilityAddTraits(.isHeader)
                if let detail { Text(detail).settingsDetailLines() }
            }
            VStack(alignment: .leading, spacing: 0, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsDivider: View {
    var body: some View {
        ZivviDivider(color: ZivviTheme.subtleDivider)
    }
}

extension View {
    func settingsDetailLines() -> some View {
        zivviFont(.callout).foregroundStyle(ZivviTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    func settingsRowInsets() -> some View { padding(.vertical, ZivviSpacing.dialogItemGap) }
}

struct FlatPanelPicker<Selection: Hashable>: View {
    let title: LocalizedStringKey
    @Binding var selection: Selection
    let options: [Selection]
    var detail: LocalizedStringKey? = nil
    var maximumMenuHeight: CGFloat? = nil
    let optionTitle: (Selection) -> Text
    @State private var showsOptions = false

    var body: some View {
        let selectedTitle = optionTitle(selection)
        SettingsControlRow {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                Text(title).zivviFont(.body)
                    .accessibilityHidden(true)
                if let detail {
                    Text(detail).settingsDetailLines()
                }
            }
        } control: {
            FlatMenu(width: 176, triggerTreatment: .outlined, restoresTriggerFocus: true, presentation: $showsOptions) {
                HStack(spacing: 8) {
                    selectedTitle.lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    FlatDisclosureChevron(.down)
                }
                .foregroundStyle(ZivviTheme.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(width: 156)
            } content: { select in
                FlatMenuItems(items: options.map { option in
                    FlatMenuItem(id: option, title: optionTitle(option), selected: option == selection) {
                        select { selection = option }
                    }
                }, maximumHeight: maximumMenuHeight)
            }
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text("\(selectedTitle)，\(showsOptions ? Text("已展开") : Text("已折叠"))"))
        }
    }
}
