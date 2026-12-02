import SwiftUI
import AgentRuntimeCore

struct ComposerSlashContext: Equatable {
    let token: String
    let prefix: String
    let tokenRange: NSRange

    init?(text: String, selection: NSRange) {
        guard text.hasPrefix("/"), selection.length == 0, selection.location > 0 else { return nil }
        let end = text.firstIndex(where: \.isWhitespace) ?? text.endIndex
        let tokenRange = NSRange(text.startIndex..<end, in: text)
        guard selection.location <= tokenRange.length,
              let prefixRange = Range(NSRange(location: 1, length: selection.location - 1), in: text)
        else { return nil }
        self.tokenRange = tokenRange
        token = String(text[..<end])
        prefix = String(text[prefixRange])
    }

    func replacement(for name: String, in text: String) -> (range: NSRange, text: String)? {
        guard let range = Range(tokenRange, in: text),
              text[range].utf8.elementsEqual(token.utf8),
              range.upperBound == text.endIndex || text[range.upperBound].isWhitespace
        else { return nil }
        return (tokenRange, "/" + name + (range.upperBound == text.endIndex ? " " : ""))
    }

    func matches(_ commands: [RuntimeSlashCommand]) -> [RuntimeSlashCommand] {
        commands.filter { $0.name.utf8.starts(with: prefix.utf8) }
    }
}

struct ComposerSlashCommands: View {
    let commands: [RuntimeSlashCommand]
    let selectedID: Data?
    let select: (RuntimeSlashCommand) -> Void

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: ZivviSpacing.menuItemGap) {
                    ForEach(commands) { command in
                        let selected = selectedID == command.id
                        Button {
                            select(command)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "/" + command.name)
                                    .zivviFont(.callout, weight: .medium)
                                if !command.description.isEmpty {
                                    Text(verbatim: command.description)
                                        .zivviFont(.caption).foregroundStyle(.secondary)
                                }
                                if let hint = command.inputHint, !hint.isEmpty {
                                    Text(verbatim: hint)
                                        .zivviFont(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(FlatControlButtonStyle(isSelected: selected))
                        .focusable(false)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .id(command.id)
                    }
                }
                .padding(AnchoredCardStyle.compactInset)
            }
            .frame(maxHeight: 196)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: selectedID) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
        .flatSurface(ZivviTheme.surface, radius: AnchoredCardStyle.cornerRadius)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agent 斜杠命令")
        .accessibilityIdentifier("acp-slash-commands")
    }
}
