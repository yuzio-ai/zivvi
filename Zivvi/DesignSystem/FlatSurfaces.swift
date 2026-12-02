import SwiftUI

extension View {
    func flatPanelContent(background: Color = ZivviTheme.pageBackground) -> some View {
        foregroundStyle(ZivviTheme.primaryText, ZivviTheme.secondaryText)
            .background(background)
    }

    func flatSurface(_ fill: Color = ZivviTheme.surface, radius: CGFloat = 8,
                     border: Color = ZivviTheme.border) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return background(fill, in: shape)
            .overlay { shape.strokeBorder(border, lineWidth: 1).allowsHitTesting(false) }
    }

    func flatInputSurface() -> some View {
        modifier(FlatInputSurface())
    }
}

private struct FlatInputSurface: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .focused($focused)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .flatSurface(ZivviTheme.workspace, border: ZivviTheme.inputBorder(focused: focused))
    }
}
