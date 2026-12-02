import Foundation

/// Shared by the SwiftUI composer and AppKit transcript without constraining either viewport.
enum WorkbenchReadingColumn {
    static let maximumWidth: CGFloat = 800
    static let minimumGutter: CGFloat = 24

    static func width(in viewport: CGFloat) -> CGFloat {
        min(maximumWidth, max(0, viewport - 2 * minimumGutter))
    }

    static func inset(in viewport: CGFloat) -> CGFloat {
        max(0, (viewport - width(in: viewport)) / 2)
    }
}
