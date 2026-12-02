import SwiftUI

struct FeedbackBanner: View {
    let text: String
    let warning: Bool
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            LightningIconView(warning ? .exclamationmarkTriangle : .infoCircle, size: 14)
            Text(text).zivviFont(.callout).textSelection(.enabled)
            Spacer(minLength: 0)
        }.padding(ZivviSpacing.contentInset).frame(maxWidth: .infinity, alignment: .leading)
            .flatSurface(ZivviTheme.mutedSurface, radius: 10)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .accessibilityElement(children: .ignore).accessibilityLabel(text)
    }
}
