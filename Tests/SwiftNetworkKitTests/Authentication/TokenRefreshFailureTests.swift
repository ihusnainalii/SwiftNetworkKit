import Foundation
import Testing

@_spi(SwiftNetworkKitTesting) @testable import SwiftNetworkKit

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only a refresh the server rejected ends the session. Being offline must not sign the user out.
@Suite("Token refresh failures")
struct TokenRefreshFailureTests {

    private struct SecureEndpoint: Endpoint {
        struct Response: Codable, Sendable { let v: String }
        let path = "/me"
        var authentication: AuthRequirement = .required
    }

    private static func context(_ status: Int) -> ResponseContext {
        ResponseContext(
            statusCode: status, headers: HTTPHeaders(), data: nil,
            request: URLRequest(url: URL(string: "https://auth.example.com/token")!))
    }

    private static let temporary: [any Error & Sendable] = [
        NetworkError.noInternet,
        NetworkError.timeout,
        NetworkError.cancelled,
        NetworkError.server(context(503)),
        NetworkError.rateLimited(retryAfter: 1, context(429)),
        NetworkError.sslPinningFailed(host: "auth.example.com"),
        URLError(.notConnectedToInternet),
        URLError(.cannotFindHost),
        CancellationError(),
        OAuthError.tokenRequestFailed(status: 408, body: nil),
        OAuthError.tokenRequestFailed(status: 429, body: nil),
        OAuthError.tokenRequestFailed(status: 500, body: nil),
        OAuthError.tokenRequestFailed(status: 503, body: nil),
    ]

    private static let rejected: [any Error & Sendable] = [
        NetworkError.sessionExpired,
        NetworkError.unauthorized(context(401)),
        OAuthError.tokenRequestFailed(status: 400, body: #"{"error":"invalid_grant"}"#),
        OAuthError.tokenRequestFailed(status: 401, body: nil),
    ]

    @Test("a temporary refresh failure keeps the tokens and the session", arguments: temporary)
    func temporaryFailureKeepsSession(failure: any Error & Sendable) async throws {
        let expired = Counter()
        let storage = InMemoryTokenStorage(seed: TokenPair(accessToken: "old", refreshToken: "r"))
        let manager = TokenManager(
            storage: storage,
            refresh: { _ in throw failure },
            onSessionExpired: { await expired.increment() }
        )

        let error = await #expect(throws: NetworkError.self) {
            try await manager.refreshedToken(forRetryOf: RequestID())
        }
        #expect(error?.code == .tokenRefreshFailed)
        #expect(await expired.value == 0)
        #expect(try await storage.refreshToken() == "r")
    }

    @Test("a rejected refresh clears the tokens and ends the session", arguments: rejected)
    func rejectedRefreshEndsSession(failure: any Error & Sendable) async throws {
        let expired = Counter()
        let storage = InMemoryTokenStorage(seed: TokenPair(accessToken: "old", refreshToken: "r"))
        let manager = TokenManager(
            storage: storage,
            refresh: { _ in throw failure },
            onSessionExpired: { await expired.increment() }
        )

        await #expect(throws: NetworkError.self) {
            try await manager.refreshedToken(forRetryOf: RequestID())
        }
        #expect(await expired.value == 1)
        #expect(try await storage.currentTokenPair() == nil)
    }

    @Test("the same request can refresh again after a temporary failure")
    func sameRequestCanRetry() async throws {
        let attempts = Counter()
        let expired = Counter()
        let manager = TokenManager(
            storage: InMemoryTokenStorage(seed: TokenPair(accessToken: "old", refreshToken: "r")),
            refresh: { _ in
                await attempts.increment()
                if await attempts.value == 1 { throw NetworkError.timeout }
                return TokenPair(accessToken: "new", refreshToken: "r2")
            },
            onSessionExpired: { await expired.increment() }
        )

        let id = RequestID()
        await #expect(throws: NetworkError.self) { try await manager.refreshedToken(forRetryOf: id) }
        #expect(try await manager.refreshedToken(forRetryOf: id) == "new")
        #expect(await expired.value == 0)
    }

    @Test("opening the app offline with an expired access token does not sign the user out")
    func offlineProactiveRefresh() async throws {
        let expired = Counter()
        let storage = InMemoryTokenStorage(
            seed: TokenPair(accessToken: "old", refreshToken: "r", expiresAt: Date(timeIntervalSinceNow: -10)))
        var config = NetworkConfiguration(baseURL: "https://api.example.com")
        config.retry = .none
        config.tokenStorage = storage
        let client = NetworkClient(
            configuration: config,
            transport: MockNetworkTransport(),
            refresh: { _ in throw NetworkError.noInternet },
            onSessionExpired: { await expired.increment() }
        )

        await #expect(throws: NetworkError.self) { try await client.request(SecureEndpoint()) }
        #expect(await expired.value == 0)
        #expect(try await storage.refreshToken() == "r")
    }
}
