import AppKit
import SwiftUI

struct UserMessageBrandBadge: View {
    static let cornerRadius: CGFloat = 7
    static let strokeWidth: CGFloat = 2.5
    static let leadingOffset: CGFloat = 14
    static let horizontalPadding: CGFloat = 8

    @Environment(\.zivviTypography) private var typography
    let text: String

    static func height(for typography: ZivviTypography) -> CGFloat {
        max(22, ceil(typography.pointSize(for: .caption) + 10.5))
    }

    static func topOverhang(for typography: ZivviTypography) -> CGFloat {
        ceil(height(for: typography) / 2 + strokeWidth)
    }

    static func bubbleTopInset(for typography: ZivviTypography) -> CGFloat {
        max(16, topOverhang(for: typography) + 2)
    }

    static func minimumBubbleWidth(for typography: ZivviTypography) -> CGFloat {
        let baseFont = typography.nsFont(.caption, weight: .semibold)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let textWidth = ceil((BrandCopy.userMessage as NSString).size(withAttributes: [.font: italicFont]).width)
        let badgeWidth = textWidth + 2 * horizontalPadding
        return max(72, badgeWidth + leadingOffset + UserMessageSurface.cornerRadius)
    }

    var body: some View {
        let height = Self.height(for: typography)
        let innerShape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let outerShape = RoundedRectangle(cornerRadius: Self.cornerRadius + Self.strokeWidth, style: .continuous)
        Text(verbatim: text)
            .italic()
            .zivviFont(.caption, weight: .semibold)
            .foregroundStyle(ZivviTheme.brandBadgeText)
            .fixedSize()
            .padding(.horizontal, Self.horizontalPadding)
            .frame(height: height)
            .background(ZivviTheme.lightningYellow, in: innerShape)
            .background {
                outerShape
                    .fill(ZivviTheme.pageBackground)
                    .padding(-Self.strokeWidth)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct UserMessageSurface: ViewModifier {
    static let horizontalInset: CGFloat = 16
    static let verticalInset: CGFloat = 12
    static let bottomInset: CGFloat = 13
    static let cornerRadius: CGFloat = 12

    @Environment(\.zivviTypography) private var typography
    @Environment(\.colorSchemeContrast) private var contrast
    var isVisible = true
    var reservesTopBadgeInset = false
    var maxWidth: CGFloat? = nil

    private var resolvedHorizontalInset: CGFloat {
        guard isVisible else { return 0 }
        guard let maxWidth else { return Self.horizontalInset }
        return min(Self.horizontalInset, max(0, floor((maxWidth - 1) / 2)))
    }

    private var resolvedTopInset: CGFloat {
        guard isVisible else { return 0 }
        guard reservesTopBadgeInset else { return Self.verticalInset }
        return UserMessageBrandBadge.bubbleTopInset(for: typography)
    }

    private var resolvedBottomInset: CGFloat {
        guard isVisible else { return 0 }
        return reservesTopBadgeInset ? Self.bottomInset : Self.verticalInset
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        content
            .padding(.horizontal, resolvedHorizontalInset)
            .padding(.top, resolvedTopInset)
            .padding(.bottom, resolvedBottomInset)
            .background(isVisible ? ZivviTheme.userMessageSurface : .clear, in: shape)
            .overlay {
                if isVisible && contrast == .increased {
                    shape.strokeBorder(ZivviTheme.border, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
    }
}
