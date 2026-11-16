import Foundation

/// Carries out what connected apps such as Claude ask of this Mac through the
/// notes server. The server lists this Mac's tools to them, from the catalog
/// sent here, and holds each call until this Mac picks it up: a request that
/// waits up to 25 seconds for one, made again as soon as it returns. Each
/// call runs with `AgentTools` and its result goes back to the server.
@MainActor
final class AgentRelay {
    weak var model: AppModel?
    private var loop: Task<Void, Never>?
    /// The token the catalog was last sent with, so it goes again after signing in anew.
    private var catalogSentWith: String?

    func start(_ sharing: Sharing) {
        guard loop == nil else { return }
        loop = Task { [weak self, weak sharing] in
            var failures = 0
            while !Task.isCancelled {
                guard let self, let sharing else { return }
                guard sharing.isSignedIn, let server = sharing.server, self.model != nil else {
                    try? await Task.sleep(for: .seconds(30))
                    continue
                }
                do {
                    try await self.poll(server)
                    failures = 0
                } catch NotesServer.Failure.signedOut {
                    try? await Task.sleep(for: .seconds(60))
                } catch NotesServer.Failure.server(let status, _) where status == 404 || status == 405 {
                    // A server from before connected apps.
                    try? await Task.sleep(for: .seconds(600))
                } catch {
                    // Offline or asleep: try again soon, then every 10 seconds, so the
                    // server, which counts a Mac gone after 15 quiet seconds, sees it back quickly.
                    failures += 1
                    try? await Task.sleep(for: .seconds(min(pow(2, Double(failures)), 10)))
                }
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        catalogSentWith = nil
    }

    private struct Request {
        let id: String
        let tool: String
        let arguments: [String: Any]
        let app: String
    }

    private struct Result: Encodable {
        let text: String
        let isError: Bool
    }

    private func poll(_ server: NotesServer) async throws {
        if catalogSentWith != server.token {
            let body = try JSONSerialization.data(withJSONObject: ["tools": AgentTools.catalog])
            _ = try await server.data("PUT", "/api/mac/agent/tools", json: body)
            catalogSentWith = server.token
        }
        let data = try await server.data("GET", "/api/mac/agent/next", body: nil as NotesServer.Empty?, timeout: 45)
        guard !data.isEmpty,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = object["id"] as? String, let tool = object["tool"] as? String
        else { return }
        let request = Request(
            id: id, tool: tool, arguments: object["arguments"] as? [String: Any] ?? [:],
            app: (object["app"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "An agent")
        // The next request goes out at once, so calls don't wait on each other's network.
        Task { await self.handle(request, server) }
    }

    private func handle(_ request: Request, _ server: NotesServer) async {
        guard let model else { return }
        let result = await AgentTools.call(request.tool, arguments: request.arguments, app: request.app, model: model)
        for attempt in 0..<3 {
            do {
                _ = try await server.send(
                    "POST", "/api/mac/agent/results/\(request.id)", body: Result(text: result.text, isError: result.isError),
                    as: NotesServer.Empty.self)
                return
            } catch NotesServer.Failure.server(let status, _) where status == 404 {
                // The server stopped waiting for it.
                return
            } catch {
                try? await Task.sleep(for: .seconds(Double(attempt + 1)))
            }
        }
    }
}
