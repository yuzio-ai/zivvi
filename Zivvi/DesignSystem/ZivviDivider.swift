import SwiftUI

struct ZivviDivider: View {
    @Environment(\.pixelLength) private var pixelLength
    var axis: Axis = .horizontal
    var color = ZivviTheme.border

    var body: some View {
        Rectangle().fill(color)
            .frame(width: axis == .vertical ? pixelLength : nil, height: axis == .horizontal ? pixelLength : nil)
            .accessibilityHidden(true)
    }
}
