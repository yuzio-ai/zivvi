import SwiftUI
import AgentRuntimeCore

struct ACPElicitationView: View {
    let request: RuntimeInteraction
    let elicitation: RuntimeElicitation
    let submitting: Bool
    let reply: (InteractionResponse) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                Text(request.title).zivviFont(.title3, weight: .semibold)
                Text(verbatim: request.message).textSelection(.enabled)
            }
            switch elicitation {
            case .form(let definitions):
                ACPElicitationForm(fields: definitions, reply: reply).id(request.id)
            case .url(let url):
                ACPElicitationURL(url: url, reply: reply).id(request.id)
            }
        }
        .disabled(submitting)
    }
}

private struct ElicitationActions<Submit: View>: View {
    let reply: (InteractionResponse) -> Void
    @ViewBuilder let submit: Submit

    var body: some View {
        HStack {
            Button("取消") { reply(.cancelled) }
                .keyboardShortcut(.cancelAction)
            Button("拒绝") { reply(.confirmed(false)) }
            Spacer()
            submit
        }
        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
    }
}

private struct ACPElicitationForm: View {
    let fields: [RuntimeElicitationField]
    let reply: (InteractionResponse) -> Void
    @State private var values: [Data: RuntimeElicitationValue] = [:]
    @State private var numberDrafts: [Data: String] = [:]
    @State private var submitted = false
    @State private var encodingError = false
    @State private var populatedDefaults = false
    @State private var validationFailure: Data?
    @State private var validationTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            ScrollView {
                VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
                    ForEach(fields) { field in
                        ACPElicitationFieldView(
                            field: field,
                            value: Binding(get: { values[field.id] }, set: { values[field.id] = $0 }),
                            numberDraft: Binding(get: { numberDrafts[field.id] }, set: { numberDrafts[field.id] = $0 }),
                            showRequiredError: submitted, validationFailed: validationFailure == field.id)
                    }
                }
            }
            .frame(maxHeight: 320)
            .disabled(!populatedDefaults || validationTask != nil)
            if encodingError {
                Text("表单回复过长，无法提交。").foregroundStyle(ZivviTheme.errorText)
            }
            ElicitationActions(reply: reply) {
                Button("提交") { submit() }
                    .disabled(!populatedDefaults || validationTask != nil)
            }
        }
        .task {
            guard !populatedDefaults else { return }
            let fields = fields
            let defaults = await Task.detached {
                fields.compactMap { field -> (Data, RuntimeElicitationValue)? in
                    guard let initial = field.defaultValue, field.accepts(initial) else { return nil }
                    return (field.id, initial)
                }
            }.value
            guard !Task.isCancelled else { return }
            populatedDefaults = true
            for (id, initial) in defaults {
                values[id] = initial
                switch initial {
                case .number(let number): numberDrafts[id] = String(number)
                case .integer(let number): numberDrafts[id] = String(number)
                default: break
                }
            }
        }
        .onChange(of: values) { _, _ in validationFailure = nil }
        .onDisappear {
            validationTask?.cancel()
            validationTask = nil
        }
    }

    private func submit() {
        guard populatedDefaults, validationTask == nil else { return }
        submitted = true
        encodingError = false
        validationFailure = nil
        let fields = fields
        let values = values
        let drafts = numberDrafts
        validationTask = Task {
            let invalid = await Task.detached {
                fields.first { field in
                    !field.accepts(values[field.id]) || (drafts[field.id] != nil && values[field.id] == nil)
                }?.id
            }.value
            guard !Task.isCancelled else { return }
            validationTask = nil
            if let invalid {
                validationFailure = invalid
                return
            }
            let content = NSMutableDictionary(capacity: values.count)
            for field in fields {
                if let value = values[field.id] {
                    content.setObject(value.jsonValue, forKey: field.name as NSString)
                }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: content),
                  data.count <= 65_536, let encoded = String(data: data, encoding: .utf8) else {
                encodingError = true
                return
            }
            reply(.value(encoded))
        }
    }
}

private struct ACPElicitationFieldView: View {
    let field: RuntimeElicitationField
    @Binding var value: RuntimeElicitationValue?
    @Binding var numberDraft: String?
    let showRequiredError: Bool
    let validationFailed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
            HStack {
                Text(verbatim: field.title)
                if field.required {
                    Text("必填").foregroundStyle(ZivviTheme.secondaryText)
                }
                Spacer()
                if !field.required && (value != nil || numberDraft != nil) {
                    Button("清除") {
                        value = nil
                        numberDraft = nil
                    }
                    .accessibilityLabel("清除\(field.title)")
                } else if value == nil, let emptyValue, field.accepts(emptyValue, includingPattern: false) {
                    Button("使用空值") { value = emptyValue }
                        .accessibilityLabel("为\(field.title)使用空值")
                }
            }
            if let description = field.description {
                Text(verbatim: description).foregroundStyle(ZivviTheme.secondaryText)
            }
            input
            if value == nil, numberDraft == nil, field.required, showRequiredError {
                Text("请填写此字段。").foregroundStyle(ZivviTheme.errorText)
            } else if validationFailed || ((value != nil || numberDraft != nil)
                       && (value == nil || !field.accepts(value, includingPattern: false))) {
                Text("此值不符合字段要求。").foregroundStyle(ZivviTheme.errorText)
            }
        }
    }

    private var emptyValue: RuntimeElicitationValue? {
        switch field.kind {
        case .string where field.choices.isEmpty: .string("")
        case .array: .array([])
        default: nil
        }
    }

    @ViewBuilder private var input: some View {
        switch field.kind {
        case .array:
            ForEach(field.choices) { choice in
                Toggle(isOn: Binding(get: {
                    if case .array(let entries) = value { return entries.contains { $0.utf8.elementsEqual(choice.value.utf8) } }
                    return false
                }, set: { selected in
                    var ids = Set<Data>()
                    if case .array(let entries) = value { ids = Set(entries.map { Data($0.utf8) }) }
                    if selected { ids.insert(choice.id) } else { ids.remove(choice.id) }
                    value = .array(field.choices.filter { ids.contains($0.id) }.map(\.value))
                })) {
                    Text(verbatim: choice.title)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(field.title)
        case .boolean:
            Picker(selection: Binding<Bool?>(get: {
                if case .boolean(let selected) = value { return selected }
                return nil
            }, set: { value = $0.map(RuntimeElicitationValue.boolean) })) {
                Text("请选择").tag(nil as Bool?)
                Text("是").tag(true)
                Text("否").tag(false)
            } label: {
                Text(verbatim: field.title)
            }
            .labelsHidden()
        case .string where !field.choices.isEmpty:
            Picker(selection: Binding<Data?>(get: {
                if case .string(let selected) = value { return Data(selected.utf8) }
                return nil
            }, set: { selected in
                value = field.choices.first { $0.id == selected }.map { .string($0.value) }
            })) {
                Text("请选择").tag(nil as Data?)
                ForEach(field.choices) { choice in Text(verbatim: choice.title).tag(choice.id) }
            } label: {
                Text(verbatim: field.title)
            }
            .labelsHidden()
        case .string:
            TextField(text: Binding(get: {
                if case .string(let text) = value { return text }
                return ""
            }, set: { value = .string($0) })) { Text(verbatim: field.title) }
        case .integer, .number:
            TextField(text: Binding(get: { numberDraft ?? "" }, set: { text in
                numberDraft = text.isEmpty ? nil : text
                value = field.kind == .integer ? Int(text).map(RuntimeElicitationValue.integer)
                    : Double(text).map(RuntimeElicitationValue.number)
            })) { Text(verbatim: field.title) }
        }
    }
}

struct ACPElicitationURLAttempt {
    private enum State { case idle, opening(UUID), opened, failed }
    private var state = State.idle
    var failed: Bool { if case .failed = state { true } else { false } }
    var locked: Bool {
        switch state {
        case .opening, .opened: true
        case .idle, .failed: false
        }
    }

    mutating func begin() -> UUID {
        let token = UUID()
        state = .opening(token)
        return token
    }

    mutating func finish(_ token: UUID, opened: Bool) -> Bool {
        guard case .opening(let current) = state, current == token else { return false }
        state = opened ? .opened : .failed
        return opened
    }

    mutating func invalidate() { state = .idle }
}

private struct ACPElicitationURL: View {
    let url: URL
    let reply: (InteractionResponse) -> Void
    @Environment(\.openURL) private var openURL
    @State private var attempt = ACPElicitationURLAttempt()

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogItemGap) {
            if let host = url.host {
                Text(verbatim: host).fontWeight(.semibold).textSelection(.enabled)
                if host.lowercased().contains("xn--") || host.hasSuffix(".") || host.unicodeScalars.contains(where: { !$0.isASCII }) {
                    Text("请核对域名。此链接的域名可能容易混淆。")
                        .foregroundStyle(ZivviTheme.secondaryText)
                }
            }
            Text(verbatim: url.absoluteString).textSelection(.enabled)
            if attempt.failed {
                Text("无法打开外部链接。").foregroundStyle(ZivviTheme.errorText)
            }
            ElicitationActions(reply: reply) {
                Button("打开浏览器") {
                    let token = attempt.begin()
                    openURL(url) { accepted in
                        if attempt.finish(token, opened: accepted) { reply(.confirmed(true)) }
                    }
                }
            }
            .disabled(attempt.locked)
        }
        .onDisappear { attempt.invalidate() }
    }
}
