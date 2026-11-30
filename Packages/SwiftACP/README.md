# SwiftACP

SwiftACP is Zivvi’s standalone ACP v1 client package. The `ACP` library uses Swift 6 and has no package dependencies. The manifest targets macOS 13 or later. Builds and tests use Xcode 27.2 on macOS 27.2.1.

```sh
swift build --package-path Packages/SwiftACP
swift test --package-path Packages/SwiftACP
```

In another Swift package, use `.package(path: "/path/to/zivvi/Packages/SwiftACP")` and add `.product(name: "ACP", package: "SwiftACP")` to the consuming target. In Xcode, add the folder as a local package and select the `ACP` product. The package follows the repository revision. The library links dynamically so Xcode frameworks and command-line schemes share a consistent product. App bundles embed and sign the ACP framework.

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
        content: [["type": "text", "text": "Summarize the session."]]
    )
    return try await turn.result()
}

enum ExampleError: Error { case missingSessionID }
```

Start one inbound consumer per connection. `receive` applies ordered backpressure and rejects unhandled requests. To provide client services, supply a request handler, advertise its matching capabilities explicitly, check the request’s session and current authorization, and reply via `client.rpc.sendResponse` or `sendErrorResponse`. The default handler cancels permission requests, declines elicitation and denies resource operations. No file or terminal execution is built into the SDK.

Use `ACPSessionRouter` to bind multiple sessions under the host’s dispatch lock or other serial executor. Serialize new-session attempts through binding or cancellation. Its routing decisions distinguish a bound session, a linked request, a connection-level notification and unknown ownership. A session close uses `.closeSession(id:)` when advertised. `client.close()` ends the entire connection. `client.cancelPrompt(sessionID:)` sends ACP turn cancellation. Cancelling the local response wait abandons that wait. An optional peer cancellation is queued off the task cancellation handler so a backpressured transport cannot block the caller. A transport error after a write can leave delivery unknown. Each request has one response waiter, including when a turn handle is shared across tasks. Caller-provided JSON-RPC request IDs are single-use on a connection. Use automatically generated IDs for routine requests.

## Transport and scope

An injected transport receives and writes complete JSON-RPC objects without a delimiter. Its single reader calls the synchronous delivery callback with bounded batches. It preserves delivery order and allows backpressure. Return on EOF, throw on read failure and use `ACPTransportFailure` for fatal writes. The optional write gate covers the first successful write. The stdio transport closes stdin to initiate peer shutdown, and the caller arranges for the peer to exit and close stdout. Closing a protocol connection makes no claim about process cleanup.

The SDK accepts one initialization attempt per connection. It supports ACP v1 for the capabilities used by Zivvi, including optional session operations, selection configuration, legacy mode and model compatibility and request cancellation. Raw call parameters and decoded wire objects carry extension fields. The compatibility parser accepts some legacy envelopes. See the [capability matrix](../../docs/design/swift-acp-sdk.md#acp-v1-能力矩阵) for supported features and limits.
