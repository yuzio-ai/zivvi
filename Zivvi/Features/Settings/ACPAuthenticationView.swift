import SwiftUI
import AgentRuntimeCore

extension RuntimeAgentAuthentication.Method {
    private var displayNameWithKind: String {
        kind == .terminal ? String(localized: "\(name)（终端）") : name
    }

    func displayName(in methods: [Self]) -> String {
        let label = displayNameWithKind
        guard Set(methods.map(\.displayNameWithKind)).count < methods.count else { return label }
        // Give every label a quoted ID so it cannot collide with an Agent-supplied name.
        let escapedID = id.unicodeScalars.map { $0.escaped(asASCII: true) }.joined()
        return "\(label) \"\(escapedID)\""
    }
}

enum ACPAuthenticationMode: String, Identifiable {
    case login, logout
    var id: Self { self }
}

struct ACPAuthenticationView: View {
    let settings: AppSettings
    let agentID: String
    let agentName: String
    var mode: ACPAuthenticationMode = .login
    var newAgent: ACPNewAgentVerification? = nil
    let onCompleted: () -> Void
    let onCancel: () -> Void

    @State private var control: (any RuntimeAgentControl)?
    @State private var authentication: RuntimeAgentAuthentication?
    @State private var operation: Task<Void, Never>?
    @State private var interactions: [RuntimeInteraction] = []
    @State private var notice: String?
    @State private var submitting = false
    @State private var connectionAttempt = 0
    @State private var connecting = false
    @State private var controlRevision: Int?
    @State private var logoutConfirmedRevision: Int?
    @State private var externalLoginRequired = false

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            Text(mode == .login ? "登录 \(agentName)" : "退出 \(agentName) 登录？")
                .zivviFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            content
            if let notice { FeedbackBanner(text: notice, warning: true) }
            HStack {
                Spacer()
                Button("取消") {
                    if let operation { operation.cancel() }
                    else { onCancel() }
                }
                .keyboardShortcut(.cancelAction)
                if mode == .logout, operation == nil, !connecting {
                    Button("退出登录", role: .destructive) {
                        logoutConfirmedRevision = settings.acpConfigurationRevision(for: agentID)
                        connectionAttempt += 1
                    }
                        .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                } else if externalLoginRequired && !connecting && operation == nil {
                    Button("重新检查") { finishExternalCheck() }
                        .buttonStyle(FlatControlButtonStyle(treatment: .prominent))
                }
            }
        }
        .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
        .accessibilityIdentifier("acp-authentication-flow")
        .task(id: connectionAttempt) {
            if mode == .login || connectionAttempt > 0 { await open() }
        }
        .onDisappear { operation?.cancel() }
    }

    @ViewBuilder private var content: some View {
        if let request = interactions.first, let elicitation = request.elicitation {
            ACPElicitationView(request: request, elicitation: elicitation, submitting: submitting, reply: reply)
                .id(request.id)
        } else if operation != nil {
            FlatProgressView(mode == .login ? "等待登录完成…" : "正在登出…")
        } else if connecting {
            FlatProgressView(mode == .login ? "正在读取登录方式…" : "正在确认登出能力…")
        } else if mode == .logout {
            Text("退出登录可能影响该智能体的现有会话及使用同一登录凭据的其他配置。历史记录将保留。")
                .settingsDetailLines()
        } else if let authentication, !authentication.methods.isEmpty {
            ForEach(authentication.methods, id: \.identity) { method in
                Button { run(methodID: method.id) } label: {
                    VStack(alignment: .leading, spacing: ZivviSpacing.dialogLabelGap) {
                        LightningLabel(verbatim: method.displayName(in: authentication.methods),
                                       icon: method.kind == .terminal ? .terminal : .personCropCircle, size: 13)
                        if let description = method.description, !description.isEmpty {
                            Text(verbatim: description).settingsDetailLines()
                        }
                    }
                }
            }
        } else if externalLoginRequired {
            Text("请使用智能体自身的登录入口，完成后返回重新检查。").settingsDetailLines()
            if settings.acpAgents.first(where: { $0.id == agentID })?.isAntigravityPreset == true ||
                newAgent?.profile.isAntigravityPreset == true {
                Text("如需重新登录，请在终端执行 agy acp --login。").settingsDetailLines()
            }
        } else if notice != nil {
            Button("重试连接") { connectionAttempt += 1 }
        }
    }

    private func open() async {
        connecting = true
        let revision = settings.acpConfigurationRevision(for: agentID)
        if mode == .logout, logoutConfirmedRevision != revision {
            requireNewLogoutConfirmation()
            return
        }
        notice = nil
        externalLoginRequired = false
        clearConnection()
        do {
            let opened: any RuntimeAgentControl
            if let newAgent { opened = try await settings.openNewACPAuthenticationControl(newAgent) }
            else { opened = try await settings.openACPControl(agentID: agentID) }
            let initial = await opened.authentication
            if !Task.isCancelled {
                authentication = initial.connectionID == nil ? nil : initial
                control = opened
                controlRevision = revision
                connecting = false
                if mode == .logout {
                    if initial.canLogout, logoutConfirmedRevision == settings.acpConfigurationRevision(for: agentID) {
                        run(methodID: nil)
                    } else {
                        let capabilityMissing = !initial.canLogout
                        requireNewLogoutConfirmation()
                        if capabilityMissing { notice = String(localized: "智能体当前未声明登出能力。") }
                        try await settings.closeACPAuthenticationControl(opened)
                        clearConnection()
                        return
                    }
                } else {
                    externalLoginRequired = initial.methods.isEmpty
                }
                for await envelope in opened.events {
                    guard !Task.isCancelled, control != nil else { break }
                    if envelope.instanceID == authentication?.connectionID { consume(envelope.event) }
                }
                if !Task.isCancelled { clearConnection() }
            }
            try await settings.closeACPAuthenticationControl(opened)
        } catch {
            guard !Task.isCancelled else { return }
            connecting = false
            externalLoginRequired = mode == .login && (error as? RuntimeFailure)?.kind == .authentication
            notice = (error as? RuntimeFailure)?.detail ?? error.localizedDescription
        }
    }

    private func requireNewLogoutConfirmation() {
        logoutConfirmedRevision = nil
        connecting = false
        notice = String(localized: "智能体配置已变更，请重新确认。")
    }

    private func clearConnection() {
        control = nil
        authentication = nil
        interactions = []
    }

    private func consume(_ event: AgentEvent) {
        switch event {
        case .batch(let events): events.forEach(consume)
        case .interaction(let request): interactions.append(request)
        case .interactionEnded(let id, _): interactions.removeAll { $0.id == id }
        case .notice(let message): notice = message
        case .failure(let failure): notice = failure.detail
        case .disconnected:
            authentication = nil
            interactions = []
        default: break
        }
    }

    private func run(methodID: String?) {
        guard operation == nil, let control else { return }
        if newAgent == nil, controlRevision != settings.acpConfigurationRevision(for: agentID) {
            if mode == .logout { requireNewLogoutConfirmation() }
            else { connectionAttempt += 1 }
            return
        }
        let expectedRevision = mode == .logout ? logoutConfirmedRevision : controlRevision
        if mode == .logout { logoutConfirmedRevision = nil }
        notice = nil
        operation = Task {
            defer { operation = nil }
            do {
                if newAgent != nil, let methodID {
                    try await control.authenticate(methodID: methodID)
                } else {
                    try await settings.performACPAuthentication(for: agentID, loggingOut: mode == .logout,
                                                                expectedRevision: expectedRevision) {
                        if let methodID { try await control.authenticate(methodID: methodID) }
                        else { try await control.logout() }
                    }
                }
                try await settings.closeACPAuthenticationControl(control)
                clearConnection()
                try Task.checkCancellation()
                if newAgent == nil { await settings.refreshACPAfterExternalAuthentication(agentID) }
                try Task.checkCancellation()
                onCompleted()
            } catch {
                notice = error is CancellationError ? String(localized: "已取消认证操作。")
                    : (error as? RuntimeFailure)?.detail ?? error.localizedDescription
                do { try await settings.closeACPAuthenticationControl(control) }
                catch { notice = (error as? RuntimeFailure)?.detail ?? error.localizedDescription }
                clearConnection()
            }
        }
    }

    private func finishExternalCheck() {
        guard operation == nil else { return }
        operation = Task {
            defer { operation = nil }
            do {
                if let control { try await settings.closeACPAuthenticationControl(control) }
                clearConnection()
                try Task.checkCancellation()
                if newAgent == nil {
                    try await settings.performACPAuthentication(for: agentID, expectedRevision: controlRevision) {}
                    await settings.refreshACPAfterExternalAuthentication(agentID)
                }
                try Task.checkCancellation()
                onCompleted()
            } catch {
                if !Task.isCancelled { notice = (error as? RuntimeFailure)?.detail ?? error.localizedDescription }
            }
        }
    }

    private func reply(_ answer: InteractionResponse) {
        guard let request = interactions.first, let control else { return }
        submitting = true
        Task {
            defer { submitting = false }
            do { try await control.respond(to: request, with: answer) }
            catch { notice = (error as? RuntimeFailure)?.detail ?? error.localizedDescription }
        }
    }
}
