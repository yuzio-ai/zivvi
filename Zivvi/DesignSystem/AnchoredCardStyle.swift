import SwiftUI

/// Visual defaults shared by the mouse-transparent preview and interactive popovers.
enum AnchoredCardStyle {
    static let cornerRadius: CGFloat = 8
    static let inset = ZivviSpacing.contentInset
    static let compactInset: CGFloat = 6
    static let spacing: CGFloat = 7
    static let hoverDelay: Duration = .milliseconds(500)
}

extension View {
    func anchoredPreviewCard() -> some View {
        padding(AnchoredCardStyle.inset)
            .flatSurface(radius: AnchoredCardStyle.cornerRadius)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    func anchoredCardTitle() -> some View {
        zivviFont(.callout, weight: .medium)
            .foregroundStyle(ZivviTheme.primaryText)
    }

    /// Leave the outer outline, arrow and shadow to the native popover rather than drawing a second card inside it.
    func anchoredPopoverCard(width: CGFloat, inset: CGFloat = AnchoredCardStyle.inset,
                             background: Color = ZivviTheme.pageBackground) -> some View {
        zivviFont(.callout)
            .padding(inset)
            .frame(width: width, alignment: .leading)
            .anchoredPopoverSurface(background: background)
    }

    func anchoredAdaptivePopoverCard(minWidth: CGFloat, maxWidth: CGFloat, inset: CGFloat = AnchoredCardStyle.inset,
                                     background: Color = ZivviTheme.pageBackground) -> some View {
        zivviFont(.callout)
            .padding(inset)
            .frame(minWidth: minWidth, maxWidth: maxWidth, alignment: .leading)
            .anchoredPopoverSurface(background: background)
    }

    private func anchoredPopoverSurface(background: Color) -> some View {
        flatPanelContent(background: background)
            .presentationBackground(background)
            .presentationCornerRadius(AnchoredCardStyle.cornerRadius)
    }
}
