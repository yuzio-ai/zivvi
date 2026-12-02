import SwiftUI

struct AttachmentThumbnailPlaceholder: View {
    let filename: String
    let icon: LightningIcon

    var body: some View {
        VStack(spacing: 4) {
            LightningIconView(icon, size: 15)
            Text(filename)
                .zivviFont(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(8)
        .foregroundStyle(.secondary)
    }
}

struct AttachmentThumbnailRemoveButton: View {
    let filename: String
    let isVisible: Bool
    let focus: FocusState<Bool>.Binding
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LightningIconView(.xmark, size: 11)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(FlatControlButtonStyle(treatment: .outlined, inset: false, cornerRadius: 11))
        .focused(focus)
        .help("移除 \(filename)")
        .accessibilityLabel("移除 \(filename)")
        .padding(5)
        .revealedAction(isVisible)
    }
}
