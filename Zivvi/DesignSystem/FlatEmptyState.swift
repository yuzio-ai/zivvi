import SwiftUI

struct FlatEmptyState<Actions: View>: View {
    @Environment(\.zivviTypography) private var typography

    let title: LocalizedStringKey
    let systemImage: String
    let description: Text
    let actions: Actions

    init(_ title: LocalizedStringKey, systemImage: String, description: Text,
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 10) {
            LightningIconView(systemName: systemImage, size: typography.pointSize(for: .title2))
                .frame(width: 42, height: 42)
                .flatSurface(ZivviTheme.mutedSurface, radius: 10)
            Text(title)
                .zivviFont(.title3, weight: .semibold)
                .foregroundStyle(ZivviTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
            description
                .zivviFont(.callout)
                .foregroundStyle(ZivviTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            actions
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 320)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
