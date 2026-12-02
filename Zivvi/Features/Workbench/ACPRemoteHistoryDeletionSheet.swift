import AgentRuntimeCore
import SwiftUI

/// Owns the request-scoped prompts for one history control and one deletion.
@MainActor @Observable
final class ACPRemoteHistoryDeletionInteraction {
    var request: RuntimeInteraction? { pending.first }
    private(set) var submitting = false
    private(set) var responseError: String?
    private(set) var startedRemoteRequest = false
    private var pending: [RuntimeInteraction] = []
    @ObservationIgnored private var control: (any RuntimeAgentControl)?
    @ObservationIgnored private var replyTask: Task<Void, Never>?

    func run(on control: any RuntimeAgentControl, operation: () async throws -> Void) async throws {
        self.control = control
        let events = Task {
            for await envelope in control.events {
                guard !Task.isCancelled else { return }
                consume(envelope.event)
            }
        }
        defer {
            self.control = nil
            replyTask?.cancel()
            replyTask = nil
            submitting = false
            pending.removeAll()
            responseError = nil
        }
        try await withTaskCancellationHandler {
            defer { events.cancel() }
            try await operation()
        } onCancel: {
            events.cancel()
        }
    }

    func beginRemoteRequest() { startedRemoteRequest = true }

    func respond(to request: RuntimeInteraction, with response: InteractionResponse) {
        guard let control, self.request?.id == request.id, !submitting else { return }
        submitting = true
        responseError = nil
        replyTask = Task {
            defer {
                submitting = false
                replyTask = nil
            }
            do {
                try Task.checkCancellation()
                try await control.respond(to: request, with: response)
                pending.removeAll { $0.id == request.id }
            } catch {
                if !Task.isCancelled, self.request?.id == request.id {
                    responseError = (error as? RuntimeFailure)?.detail ?? error.localizedDescription
                }
            }
        }
    }

    private func consume(_ event: AgentEvent) {
        switch event {
        case .batch(let batch):
            for child in batch { consume(child) }
        case .interaction(let request) where request.elicitation != nil && request.subagentID == nil:
            if !pending.contains(where: { $0.id == request.id }) { pending.append(request) }
        case .interactionEnded(let id, _):
            if request?.id == id { responseError = nil }
            pending.removeAll { $0.id == id }
        case .disconnected:
            pending.removeAll()
            responseError = nil
        default:
            break
        }
    }
}

struct ACPRemoteHistoryDeletionSheet: View {
    let title: String
    let operation: (ACPRemoteHistoryDeletionInteraction) async throws -> Void
    let didFinish: (String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var interaction = ACPRemoteHistoryDeletionInteraction()

    private var progressTitle: LocalizedStringKey {
        interaction.startedRemoteRequest ? "等待 Agent 确认删除" : "正在准备删除"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ZivviSpacing.dialogSectionGap) {
            Text("删除 Agent 历史").zivviFont(.title3, weight: .semibold)
            Text(verbatim: title).textSelection(.enabled)
            if let request = interaction.request, let elicitation = request.elicitation {
                ACPElicitationView(request: request, elicitation: elicitation, submitting: interaction.submitting) {
                    interaction.respond(to: request, with: $0)
                }
                if let error = interaction.responseError {
                    Text(verbatim: error).foregroundStyle(ZivviTheme.errorText)
                }
            } else {
                ProgressView(progressTitle)
                HStack {
                    Spacer()
                    Button("停止等待") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                .buttonStyle(FlatControlButtonStyle(treatment: .outlined))
            }
        }
        .padding(22)
        .frame(width: 500)
        .interactiveDismissDisabled(interaction.submitting)
        .task {
            do {
                try await operation(interaction)
                didFinish(nil)
            } catch is CancellationError {
                didFinish(interaction.startedRemoteRequest
                    ? String(localized: "已停止等待，远端删除结果尚未确认。")
                    : nil)
            } catch {
                didFinish((error as? RuntimeFailure)?.detail ?? error.localizedDescription)
            }
        }
    }
}
