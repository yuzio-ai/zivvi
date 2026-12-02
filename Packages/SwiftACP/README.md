# SwiftACP

SwiftACP is a standalone ACP v1 client package. The `ACP` library uses Swift 6 and has no package dependencies. The manifest targets macOS 13 or later. Run these commands from the package directory:

```sh
swift build
swift test
```

In another Swift package, use `.package(path: "/path/to/SwiftACP")` and add `.product(name: "ACP", package: "SwiftACP")` to the consuming target. In Xcode, add the package directory as a local package and select the `ACP` product. The product links dynamically. App bundles that use it must embed and sign it.

## Code formatting

From the package directory, use Xcode 27.2 and the included [`.swift-format`](.swift-format) configuration.

```sh
xcrun swift-format lint --strict --recursive Package.swift Sources Tests
xcrun swift-format format --in-place --recursive Package.swift Sources Tests
```

## Connect a client

Supply an `ACPTransport` for a running peer. `ACPStdioTransport(input:output:)` accepts the writable end of stdin and the readable end of stdout. Its write path serializes frames, appends LF and avoids SIGPIPE. The host owns the process, stderr, supervision and any persistent state.

```swift
import ACP

func runTurn(transport: any ACPTransport, cwd: String) async throws -> ACPPromptResponse {
    let client = ACPClient(transport: transport)
    let inbound = Task {
        try await client.receive { notification in
            if notification.method == ACPProtocol.Method.sessionUpdate {
                // Deliver the update to the session identified by params["sessionId"].
            }
        }
    }
    defer {
        client.close()
        inbound.cancel()
    }

    _ = try await client.initialize(info: .init(name: "example", version: "1.0"))
    let created = try await client.call(.newSession(cwd: cwd))
    if let error = created.error { throw error }
    guard let id = created.resultRecord?["sessionId"] as? String else {
        throw ExampleError.missingSessionID
    }
    let turn = try await client.startPrompt(
        sessionID: id,
        contentBlocks: [.text("Summarize the session.")]
    )
    return try await turn.result()
}

enum ExampleError: Error { case missingSessionID }
```

Start one inbound consumer per connection. `receive` applies ordered backpressure and rejects unhandled requests. To provide client services, advertise the corresponding capability and check the request’s session and current authorization in your handler. The connection replies with `-32601` to unadvertised file and terminal requests before dispatch. In manual mode, reply with `client.rpc.sendResponse` or `sendErrorResponse`. The default handler cancels permission requests, declines elicitation and denies resource operations. The host performs any file or terminal operations.

Use `ACPSessionRouter` to bind multiple sessions under the host’s dispatch lock or other serial executor. Serialize new-session attempts through binding or cancellation. Its routing decisions distinguish a bound session, a linked request, a connection-level notification and unknown ownership. A session close uses `.closeSession(id:)` when advertised. `client.close()` ends the entire connection. `client.cancelPrompt(sessionID:)` sends ACP turn cancellation. Cancelling the local response wait abandons that wait. An optional peer cancellation is queued off the task cancellation handler so a backpressured transport cannot block the caller. A transport error after a write can leave delivery unknown. Each request has one response waiter, including when a turn handle is shared across tasks. Caller-provided JSON-RPC request IDs are single-use on a connection. Use automatically generated IDs for routine requests.

## Conversation updates and managed reverse requests

`ACPContentBlock` supports text, images, audio, resource links and embedded text or binary resources. Its wire snapshot retains metadata and unfamiliar inbound types. Every `ACPClient` prompt entry point validates the entire payload before writing, including the raw `JSONRecord` entry points. Image, audio and embedded resources require the corresponding advertised prompt capability. Parse `ACPMessageChunk` from `session/update` content and project it in receive order. Scope message identities by session and chunk kind. Parse `ACPToolCall` for announcements and `ACPToolCallUpdate` for subsequent updates and permission details. Use `applying(to:)` to merge v1 tool fields. On tool updates, omitted and null fields keep the previous value. Collections are replaced as a whole and an empty array clears them.

For automatic cancellation of Agent-initiated requests, construct the client with `managesIncomingRequests: true` and run one `receiveManaged(onNotification:onRequest:)` consumer. A host with its own routing loop can use `request.managed` on frames drained from the same connection. Check the request against the current session and authorization before performing any operation. Use the handle's `respond` methods or `rejectUnhandled` for the response, and hand off long-running work so the consumer remains available.

```swift
let client = ACPClient(transport: transport, managesIncomingRequests: true)
try await client.receiveManaged(onNotification: { notification in
    // Route ordered session updates.
}, onRequest: { incoming in
    // Handle methods your client advertised, or use the default reply.
    try? client.rejectUnhandled(incoming.request)
})
```

Use `onCancellation` to stop pending work or dismiss an interaction. Call `claimExecution()` immediately before committing a side effect and return the operation's actual result after a successful claim. The SDK settles permission requests with the cancelled outcome and elicitations with the `cancel` action. Other cancelled requests receive `-32800`. On a managed connection, `cancelPrompt(sessionID:)` settles the target turn's interactions. Descendant interactions settle when each descendant reports live `idle` with `stopReason: "cancelled"`. Load replay never changes this decision. Continue awaiting the original Prompt result. Use `rpc.requestCancellation(id:)` to send an individual cancellation notification while retaining its response waiter.

The host settles pending permissions with `cancelled` when sending `session/cancel` in manual mode. In managed mode, reply through the request instance. ID-only response calls throw `ACPClientError.managedResponseRequired`. Pass `metadata:` to `cancelPrompt` or `requestCancellation` to attach a `_meta` object. [ACP v1 content](https://agentclientprotocol.com/protocol/v1/content) · [Tool calls](https://agentclientprotocol.com/protocol/v1/tool-calls) · [Request cancellation](https://agentclientprotocol.com/protocol/v1/cancellation)

Custom dispatchers sharing a managed connection can associate request-scoped URL elicitations with a unique endpoint ID using `incoming.associateRequestScopedURL(with:)` before dispatch. A matched completion exposes that ID as `notification.requestScopedElicitationOwner`. When detaching the endpoint, call `rpc.detachRequestScopedURLs(owner:)` in the same ordered dispatch context and ignore queued completions for that endpoint. The reservation for an accepted URL can outlive its parent request until the endpoint detaches or the URL completes.

## Transport and scope

An injected transport receives and writes complete JSON-RPC objects without a delimiter. Its single reader calls the synchronous delivery callback with bounded batches. It preserves delivery order and allows backpressure. Return on EOF, throw on read failure and use `ACPTransportFailure` for fatal writes. The optional write gate covers the first successful write. The stdio transport closes stdin to initiate peer shutdown, and the caller arranges for the peer to exit and close stdout. Closing a protocol connection makes no claim about process cleanup.

The SDK accepts one initialization attempt per connection. Each frame carries one JSON object with `jsonrpc: "2.0"`. Request and notification parameters, when present, must be an object or an array. Each response must contain exactly one of `result` and `error`. IDs are strings, integer literals, or explicit `null`. A missing `id` identifies a notification. Error codes are integer literals. Raw call parameters and decoded wire objects carry extension fields. [JSON-RPC 2.0](https://www.jsonrpc.org/specification)

## API migration

- Unwrap `ACPUsageSnapshot.parse` before updating context usage. `used` and `size` are `UInt64`. Read the amount and currency together through `cost`.
- Use `JSONRPCRequest.terminalOutputByteLimit()` to read the optional `UInt64` from `terminal/create`. Apply any local maximum before converting to a platform integer or starting the process.
- `ACPElicitationPayload.form` returns an array of properties. Each property exposes its wire key as `name`, its UTF-8 identity as `id`, its original JSON as `record`, and its validated count limits as `minimumCount` and `maximumCount`. Use `normalizedRecord` when rendering fields or applying defaults. It applies the protocol's per-field fallbacks and retains valid entries of multi-select defaults in wire order. Test required membership with `required.contains(property.id)`. Preserve distinct wire names when encoding response content by using an `NSDictionary` with `NSString` keys. An explicit `null` parent request ID remains `JSONRPCID.null`. An absent parent request ID is `nil`. Treat protocol string IDs as opaque, including the empty string.
- `ACPPlanEntry.parseList` returns `nil` for a malformed list container and filters invalid entries from valid arrays. Select configuration exposes `optionGroups` for group metadata and empty groups. `options` remains the flattened view.
- `JSONLFramer.feed` returns a batch. Consume its frames before handling a terminal framing failure. An oversized frame ends the stream after the valid prefix.

## Extension methods and metadata

Advertise each extension under `clientCapabilities._meta`. Use reverse-DNS names such as `com.example/workspaceEvents` for metadata keys and `_com.example/workspace/list` for methods. Attach custom data to the `_meta` field of standard ACP objects that define it. `ACPInitializeResult.metadata` exposes the top-level response metadata. `agentCapabilities.metadata` exposes the Agent's capability metadata, and `rawCapabilities` retains the complete advertised capability object, including nested metadata and unknown fields. The caller interprets extension declarations. [ACP v1 extensibility](https://agentclientprotocol.com/protocol/v1/extensibility)

Use `ACPCall(method:positionalParams:)` and `rpc.sendNotification(method:positionalParams:)` when an extension defines array parameters. The existing `params:` APIs accept named parameters.

```swift
import ACP

func runWorkspaceExtension(
    on client: ACPClient, onWorkspaceChanged: @escaping @Sendable (Int) -> Void
) async throws {
    let inbound = Task {
        try await client.receive(onNotification: { notification in
            if notification.method == "_com.example/workspace/changed",
               let version = notification.params["version"] as? Int {
                onWorkspaceChanged(version)
            }
        })
    }
    defer {
        inbound.cancel()
        client.close()
    }

    let handshake = try await client.initialize(
        info: .init(name: "Example Client", version: "1.0"),
        capabilities: ["_meta": ["com.example/workspaceEvents": true]]
    )
    guard handshake.agentCapabilities.metadata?.record["com.example/workspace"] as? Bool == true else { return }
    let response = try await client.call(.init(method: "_com.example/workspace/list"))
    if let error = response.error { throw error }
    try client.rpc.sendNotification(method: "_com.example/workspace/listReceived")
}
```

The default request handler replies to unknown extension requests with `-32601`. A custom request handler can call `rejectUnhandled(_:)` for methods it does not implement. Unknown extension notifications can be ignored without a response.

## ACP v1 coverage

The SDK validates successful `session/new` results before registering the session or delivering the response. An invalid `sessionId` throws `ACPClientError.invalidSessionCreationResult`. Reusing an ID already established on the connection throws `ACPClientError.reusedSessionID`. Loading or resuming an existing session continues to use its original ID.

The SDK handles the core prompt lifecycle and provides capability-gated calls for `session/load`, `session/resume`, `session/list`, `session/delete`, `session/close`, and `logout`. It models string-valued Select configuration and the wire messages for file, terminal, permission, and Elicitation requests. The host advertises and runs any client services it supplies, including terminal authentication. Managed reverse requests provide per-instance cancellation and a single response. Hosts own authorization and can use the cancellation signal to stop their pending work. [ACP v1 schema](https://agentclientprotocol.com/protocol/v1/schema) · [Request cancellation](https://agentclientprotocol.com/protocol/v1/cancellation)

After initialization, use `client.listSessions()` to fetch the first page without a directory filter. Keep the same filter across pages and pass each `nextCursor` unchanged. Use `ACPSessionInfoUpdate(notification)` inside your existing notification handler. Apply its title and activity timestamp patches to the current session state.

```swift
let firstPage = try await client.listSessions(cwd: workspacePath)
if let cursor = firstPage.nextCursor {
    let nextPage = try await client.listSessions(cwd: workspacePath, cursor: cursor)
    // Consume nextPage.sessions in order.
}

let receipt = try await client.closeSession(id: sessionID)
switch receipt {
case .confirmed, .alreadyAbsent:
    // Release the local session endpoint.
    break
}

let setup = ACPCall.newSession(
    cwd: workspacePath,
    mcpServerConfigurations: [.stdio(name: "tools", command: "/absolute/path/to/mcp-server")]
)
let response = try await client.call(setup)
if let error = response.error { throw error }
```

Use `ACPSessionListPage.decode(_:capabilities:)` and `ACPSessionMutationReceipt.decode(_:)` when a host sends and waits separately. Generic requests keep the original JSON-RPC response. A delete receipt pertains to the Agent's history. Reported additional directories describe the listed session and grant no file access.

| Optional capability | SDK interface |
| --- | --- |
| `agentCapabilities.sessionCapabilities.list` | `ACPClient.listSessions` returns a typed page. `ACPSessionInfoUpdate` reads title and activity patches from the ordered notification stream. [Session list](https://agentclientprotocol.com/protocol/v1/session-list) |
| `agentCapabilities.sessionCapabilities.delete` and `.close` | `ACPClient.deleteSession` and `closeSession` return a typed receipt and accept `-32002` as already absent. [Unknown sessions](https://agentclientprotocol.com/protocol/v1/error#unknown-sessions) |
| `agentCapabilities.mcpCapabilities.http` and `.sse` | `ACPMCPServer` describes stdio, HTTP and SSE. The setup calls validate the typed and raw forms before writing and require the matching advertised flag for each remote transport. [MCP servers](https://agentclientprotocol.com/protocol/v1/session-setup#mcp-servers) |
| `clientCapabilities.session.configOptions.boolean` | `ACPSessionConfigOption` parses mixed Select and Boolean snapshots. `ACPCall.setConfigOption` accepts either a string or a Boolean. [Config options](https://agentclientprotocol.com/protocol/v1/session-config-options#boolean-config-options) |
| Session Modes | `ACPSessionModeState.parseSetupResult` reads initial modes. `ACPCurrentModeUpdate` reads agent changes and `ACPCall.setMode` sets a root session mode. Prefer a valid `configOptions` snapshot when present. [Session Modes](https://agentclientprotocol.com/protocol/v1/session-modes) |
| Slash Commands | `ACPAvailableCommandsUpdate` parses replacements to a root session's command list, including an empty list. Send the selected command as prompt text. [Slash Commands](https://agentclientprotocol.com/protocol/v1/slash-commands) |
| `clientCapabilities.elicitation` | Advertise `form` and `url` separately. `ACPClient.receive` validates requests before dispatch. Custom dispatchers call `rejectInvalidElicitation` before routing. Unsupported modes and invalid parameters receive `-32602`. The connection delivers each URL completion at most once after its `accept` response is sent. [Elicitation](https://agentclientprotocol.com/protocol/v1/elicitation) |
| `clientCapabilities.plan` | `ACPPlanUpdate` parses identified checklist and Markdown plans. `ACPIdentifiedPlans` replaces or removes plans by ID. [Agent plan](https://agentclientprotocol.com/protocol/v1/agent-plan) |
| `clientCapabilities.session.compaction` | `ACPCompactionUpdate` and `ACPCompaction` apply updates and chunks in receive order. Maintain one value per session and compaction ID, with timeline placement on first receipt. [Session compaction](https://agentclientprotocol.com/protocol/v1/prompt-turn#session-compaction) |
| `clientCapabilities.session.notices` | `ACPNotice` preserves the severity and optional metadata. The host presents and dismisses live notices. [Session notices](https://agentclientprotocol.com/protocol/v1/prompt-turn#session-notices) |
| `clientCapabilities.subagents` | `ACPClient` tracks child identity and cancel permission. `ACPSessionRouter` routes child messages and reverse requests to the owning endpoint. `ACPSessionMessage` applies updates and chunks for directed messages. [Subagents](https://agentclientprotocol.com/protocol/v1/subagents) |
| `agentCapabilities.sessionCapabilities.additionalDirectories` | `ACPSessionSetupOptions.additionalDirectories` supplies an absolute-path list for new, load and resume. Pass the full intended list on every load and resume. [Workspace roots](https://agentclientprotocol.com/protocol/v1/session-setup#additional-workspace-roots) |
| `agentCapabilities.sessionCapabilities.systemPrompt` | `ACPSessionSetupOptions.SystemPrompt` supplies a mode and text blocks. Request validation checks the modes advertised by the Agent. [System prompt](https://agentclientprotocol.com/protocol/v1/session-setup#system-prompt) |

Use `ACPClientSessionCapabilities.adding(to:)` to opt in to the client features your host consumes. Omitted capabilities are disabled by default. Route and project updates per session. For custom dispatch with a `JSONRPCResponseBoundary`, bind the root before applying announcements, and use the recovery hooks and response boundary for load or resume. During load, apply earlier announcements as historical. `ACPClient` waits for successful session setup before allowing prompts. Custom transports may use POSIX or Windows absolute paths for the Agent's filesystem. A host accessing files applies its local path syntax and authorization checks.

With `call`, `request`, and `start` without a response boundary, SwiftACP applies subagent announcements in wire order independently of the notification consumer. Announcements before the new-session response are bound when that response identifies the root. Load announcements supply historical information. Resume cancellation becomes available after a successful response and a current capability announcement. Sending a close suspends descendant cancellation. A successful close or `resourceNotFound` removes the active subtree. An explicit rejection lifts the suspension once all close attempts are resolved. The SDK rejects attempts to overlap close and recovery on the same session until the peer replies, including when the local wait was cancelled. Close can be retried while an earlier close is pending. After transport termination, `subagent(_:belongingTo:)` returns `nil`. Hosts can retain previously presented history.

Continue using `ACPConfigOption` for Select-only consumers. Mode and configuration writes require a choice advertised for the target session. The connection validates immediately before writing, using setup results and subsequent complete configuration snapshots. An explicit `load` or `resume` rejection preserves the active session's controls and discards the attempted recovery's configuration. `session/delete` removes history and preserves SDK state for the active session, including accepted URL elicitations. Prompt content and MCP server arrays accept raw JSON objects. MCP array entries retain extension fields when validated and sent. The v1 session setup guide requires an MCP server list for `session/resume`. The stable Schema permits omission. SwiftACP sends and validates an explicit array, including an empty array when no servers are configured. `JSONRPCError.dataObject` distinguishes an omitted field from an explicit `NSNull`. [Session setup guide](https://agentclientprotocol.com/protocol/v1/session-setup#resuming-a-session) · [Stable Schema](https://github.com/agentclientprotocol/agent-client-protocol/blob/927e31867b31b1e3c961c7edee7e3680b90be718/schema/v1/schema.json)

Once a configuration setter reaches the wire, its complete success snapshot can update the active session after local cancellation or timeout. The SDK applies snapshots in receive order and tracks up to 64 unsettled configuration setters per connection. Responses, session retirement, successful recovery and connection termination release their tracking slots. The recovery snapshot includes configuration notifications received after the recovery request starts writing.

SwiftACP follows the ACP v1 Session Setup text for `session/resume`, which requires sending `mcpServers`. The Schema page lists the field without a required marker. When no servers are configured, the `ACPCall.resumeSession` builders send `"mcpServers": []`. A raw `ACPCall` for `session/resume` must include the array or the client rejects the request before writing. [Session Setup](https://agentclientprotocol.com/protocol/v1/session-setup#resuming-a-session) · [ResumeSessionRequest schema](https://agentclientprotocol.com/protocol/v1/schema#resumesessionrequest)

In manual mode, a host can call `sendRequestCancelled(id:)` after claiming cancellation to reply with `-32800` and the original request ID. Where the method defines a successful cancellation result, the host can send that result, such as a permission request's `cancelled` outcome. [ACP v1 errors](https://agentclientprotocol.com/protocol/v1/error) · [Request cancellation](https://agentclientprotocol.com/protocol/v1/cancellation)
