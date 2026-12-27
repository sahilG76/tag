import APIClient
import Foundation
import Network
import Testing

@testable import Tag

/// A local HTTP server that sets a session cookie on every answer, as the API does at sign-in, and keeps the requests
/// it got as they came over the wire.
private actor CookieServer {
    struct Request {
        let line: String
        let headers: [String: String]
    }

    private let listener: NWListener
    private(set) var requests: [Request] = []
    private var origin = ""

    init() throws {
        listener = try NWListener(using: .tcp)
    }

    func start() async throws -> URL {
        let (ready, signal) = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { if case .ready = $0 { signal.finish() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Task { await self.serve(connection) }
        }
        listener.start(queue: .global())
        for await _ in ready {}
        origin = "http://localhost:\(try #require(listener.port).rawValue)"
        return try #require(URL(string: origin))
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) async {
        var received = Data()
        while !Self.isComplete(received) {
            guard let chunk = await Self.receive(from: connection) else { return connection.cancel() }
            received += chunk
        }
        let head = String(decoding: received, as: UTF8.self).components(separatedBy: "\r\n\r\n")[0].components(separatedBy: "\r\n")
        let headers = head.dropFirst().compactMap { line -> (String, String)? in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
        let request = Request(line: head[0], headers: Dictionary(headers, uniquingKeysWith: { $1 }))
        requests.append(request)
        connection.send(content: answer(to: request.line), completion: .contentProcessed { _ in connection.cancel() })
    }

    private func answer(to line: String) -> Data {
        let (status, body) = switch line.components(separatedBy: " ").prefix(2).joined(separator: " ") {
        case "GET /v1/me": ("401 Unauthorized", #"{"error":"unauthorized"}"#)
        case "DELETE /v1/me": ("204 No Content", "")
        case "POST /v1/me/photo":
            ("201 Created", #"{"uploadUrl":"\#(origin)/upload","method":"PUT","headers":{},"key":"photo","expiresAt":"2030-01-01T00:00:00Z"}"#)
        default: ("200 OK", "{}")
        }
        let head = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json",
            "Content-Length: \(body.utf8.count)",
            "Set-Cookie: better-auth.session_token=from-server; Path=/; Max-Age=600; HttpOnly; SameSite=Lax",
            "set-auth-token: signed-token",
            "Connection: close",
        ]
        return Data((head.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    private static func isComplete(_ data: Data) -> Bool {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
        let body = data[end.upperBound...]
        if head.contains("transfer-encoding: chunked") { return body.suffix(5) == Data("0\r\n\r\n".utf8) }
        guard let match = head.firstMatch(of: /content-length: (\d+)/), let length = Int(match.1) else { return true }
        return body.count >= length
    }

    private static func receive(from connection: NWConnection) async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }
}

private func staleCookie(_ domain: String) throws -> HTTPCookie {
    try #require(HTTPCookie(properties: [
        .name: "better-auth.session_token", .value: "stale", .domain: domain, .path: "/", .expires: Date.now + 600,
    ]))
}

@MainActor
@Suite(.serialized) struct APICookieTests {
    private func withServer(_ run: (CookieServer, URL, APIStore) async throws -> Void) async throws {
        let server = try CookieServer()
        let origin = try await server.start()
        let suite = "APICookieTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(origin.absoluteString, forKey: APIEnvironment.overrideKey)
        let api = APIStore(defaults: defaults)
        HTTPCookieStorage.shared.setCookie(try staleCookie("localhost"))
        defer {
            api.tokens.delete()
            defaults.removePersistentDomain(forName: suite)
            StoredCookies.removeAPICookies(for: .custom(origin))
        }
        try await run(server, origin, api)
        await server.stop()
    }

    @Test func noAPIRequestCarriesOrKeepsACookie() async throws {
        try await withServer { server, _, api in
            let session = APISessionBackend(api: api)
            let account = APIAccountBackend(api: api)
            let credential = ProviderCredential(provider: .google, idToken: "id", nonce: "nonce")

            let token = try await session.exchange(credential)
            #expect(token == "signed-token")
            try api.tokens.save(token)
            #expect(try await session.currentUser() == .unauthorized)
            try await account.updateProfile(ProfilePatch(onboardingStep: .taste))
            #expect(try await account.uploadPhoto(Data("photo".utf8)) == "photo")
            #expect(try await session.deleteAccount() == .deleted)
            try await session.signOut(token: token)
            _ = try await session.exchange(credential)

            let requests = await server.requests
            #expect(requests.map { $0.line.replacing(" HTTP/1.1", with: "") } == [
                "POST /api/auth/sign-in/social", "GET /v1/me", "PATCH /v1/me", "POST /v1/me/photo", "PUT /upload",
                "DELETE /v1/me", "POST /api/auth/sign-out", "POST /api/auth/sign-in/social",
            ])
            for request in requests {
                #expect(request.headers["cookie"] == nil, "\(request.line) sent a cookie")
                #expect(request.headers["origin"] == nil, "\(request.line) sent an Origin")
            }
            #expect(HTTPCookieStorage.shared.cookies?.contains { $0.value == "from-server" } == false)
        }
    }

    @Test func theTestServerSeesCookiesFromTheSharedSession() async throws {
        try await withServer { server, origin, _ in
            _ = try await URLSession.shared.data(from: origin)
            #expect(await server.requests.first?.headers["cookie"] == "better-auth.session_token=stale")
        }
    }

    @Test func removesOnlyTheAPIsCookies() throws {
        let storage = HTTPCookieStorage.sharedCookieStorage(forGroupContainerIdentifier: "APICookieTests-\(UUID().uuidString)")
        let production = try #require(APIEnvironment.productionURL.host())
        let kept = ["accounts.google.com", "web-tag-pr-12.up.railway.app"]
        for domain in [production, "api-tag-pr-12.up.railway.app", ".custom.example"] + kept {
            storage.setCookie(try staleCookie(domain))
        }
        try #require(storage.cookies?.count == 5)

        StoredCookies.removeAPICookies(for: .custom(try #require(URL(string: "http://custom.example:3000"))), from: storage)

        #expect(Set((storage.cookies ?? []).map(\.domain)) == Set(kept))
    }
}
