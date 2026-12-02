import SwiftUI

struct FlatDisclosureStyle: DisclosureGroupStyle {
    var chevronEdge: HorizontalEdge? = .trailing
    var showsHoverBackground = true
    var showsPressedBackground = true

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 7) {
                    switch chevronEdge {
                    case .leading:
                        FlatDisclosureChevron(expanded: configuration.isExpanded)
                            .accessibilityHidden(true)
                        configuration.label
                    case .trailing:
                        configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                        FlatDisclosureChevron(expanded: configuration.isExpanded)
                            .accessibilityHidden(true)
                    case nil:
                        configuration.label
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(FlatControlButtonStyle(inset: false, showsHoverBackground: showsHoverBackground,
                                                showsPressedBackground: showsPressedBackground))
            .accessibilityValue(configuration.isExpanded ? Text("已展开") : Text("已折叠"))

            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}

struct FlatDisclosureChevron: View {
    enum Direction: String {
        case forward, right, down, up
    }

    let direction: Direction
    let tint: Color
    nonisolated static let pointSize: CGFloat = 8

    init(_ direction: Direction, tint: Color = ZivviTheme.iconYellow) {
        self.direction = direction
        self.tint = tint
    }

    init(expanded: Bool) {
        self.init(expanded ? .down : .right, tint: ZivviTheme.secondaryText)
    }

    var body: some View {
        LightningIconView(systemName: "chevron.\(direction.rawValue)", size: Self.pointSize + 3, tint: tint)
            .frame(width: 12)
    }
}
