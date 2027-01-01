import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The public entry point. Compose it once, then call ``request(_:)`` (and friends) with your
/// ``Endpoint`` values — the client owns URL building, transport, authentication, status-code
/// mapping and decoding.
///
/// **Pipeline:** `build → authorize → trace → request-interceptors → send → response-interceptors →
/// map status → (401 ⇒ refresh + retry once) → decode`, wrapped in a ``RetryPolicy`` loop with
/// backoff. Logging (redacted) and metrics are emitted at each stage. Caching (M8) and request
/// management (M9) wrap ``perform(_:decode:)`` as they land — the public API does not change.
public final class NetworkClient: Sendable {

    /// The configuration this client was created with.
    public let configuration: NetworkConfiguration

    let transport: any NetworkTransport
    let interceptors: InterceptorChain
    let logFormatter: NetworkLogFormatter

    let registry = RequestRegistry()
    let queue: RequestQueue
    let deduplicator = RequestDeduplicator()
    let offlineQueue: OfflineRequestQueue?

    /// Present only when a `refresh` handler was supplied; `nil` disables automatic token refresh.
    let tokenManager: TokenManager?

    /// Creates a client.
    /// - Parameters:
    ///   - configuration: base URL, headers, timeout, auth strategy, token storage, decoders,
    ///     retry policy, interceptors, logger, metrics.
    ///   - transport: injection seam for tests. Defaults to ``URLSessionTransport``.
    ///   - refresh: how to obtain a fresh ``TokenPair`` after a 401. Omit to disable auto-refresh.
    ///   - onSessionExpired: called once when a refresh is rejected or a request 401s twice.
    public init(
        configuration: NetworkConfiguration,
        transport: (any NetworkTransport)? = nil,
        refresh: TokenManager.RefreshHandler? = nil,
        onSessionExpired: @escaping TokenManager.SessionExpiredHandler = {}
    ) {
        self.configuration = configuration
        self.transport = transport ?? Self.defaultTransport(for: configuration)
        self.queue = RequestQueue(maxConcurrent: configuration.maxConcurrentRequests)
        if let store = configuration.offlineStore, let monitor = configuration.networkMonitor {
            let offlineTransport = self.transport
            self.offlineQueue = OfflineRequestQueue(
                store: store, monitor: monitor, metrics: configuration.metrics,
                send: { request in try await offlineTransport.data(for: request).1 }
            )
        } else {
            self.offlineQueue = nil
        }
        self.interceptors = InterceptorChain(
            requestInterceptors: [TracingInterceptor(configuration.tracing)] + configuration.requestInterceptors,
            responseInterceptors: configuration.responseInterceptors
        )
        self.logFormatter = NetworkLogFormatter(
            redactor: Redactor(
                redactedHeaders: configuration.redactedHeaders,
                redactedBodyKeys: configuration.redactedBodyKeys,
                redactedQueryItems: configuration.loggedQueryItemDenylist
            )
        )
        if let refresh {
            // A dead session must not leave the previous account's responses readable.
            let cache = configuration.cache.store
            self.tokenManager = TokenManager(
                storage: configuration.tokenStorage,
                proactiveLeeway: configuration.proactiveRefreshLeeway,
                refresh: refresh,
                onSessionExpired: {
                    await cache?.removeAll()
                    await onSessionExpired()
                },
                logger: configuration.logger
            )
        } else {
            self.tokenManager = nil
        }
    }

    /// Sends the endpoint and decodes its ``Endpoint/Response``.
    ///
    /// The request runs through the concurrency queue (``NetworkConfiguration/maxConcurrentRequests``),
    /// is de-duplicated when enabled, and is registered so it can be cancelled — by cancelling the
    /// calling task, or via ``cancel(_:)`` / ``cancelAll()`` using the supplied `id`.
    @discardableResult
    public func request<E: Endpoint>(
        _ endpoint: E,
        id: RequestID = RequestID()
    ) async throws -> E.Response {
        let work = Task { try await self.dispatch(endpoint) }
        await registry.register(id) { work.cancel() }

        let result: Result<E.Response, NetworkError> = await withTaskCancellationHandler {
            do {
                return .success(try await work.value)
            } catch {
                return .failure(NetworkError.normalize(error))
            }
        } onCancel: {
            work.cancel()
        }
        // Deregister before returning, so a finished request is never still listed as in flight.
        await registry.deregister(id)
        return try result.get()
    }

    /// Cancels a specific in-flight request. No-op if it already finished.
    public func cancel(_ id: RequestID) async {
        await registry.cancel(id)
    }

    /// Cancels every in-flight request.
    public func cancelAll() async {
        await registry.cancelAll()
    }

    /// Removes every cached response. Call it when the signed-in user changes or logs out. The client
    /// also does this itself when a token refresh fails or a request 401s twice.
    public func clearCache() async {
        await configuration.cache.store?.removeAll()
    }

    /// Stops admitting queued requests. Running requests continue; new ones wait for ``resumeQueue()``.
    public func pauseQueue() async {
        await queue.pause()
    }

    /// Resumes admitting queued requests.
    public func resumeQueue() async {
        await queue.resume()
    }

    /// A stream of outcomes for requests that were queued while offline and later replayed.
    public func offlineReplayEvents() async -> AsyncStream<OfflineReplayEvent> {
        guard let offlineQueue else { return AsyncStream { $0.finish() } }
        return await offlineQueue.events()
    }

    /// Replays any queued offline requests now (also happens automatically on reconnect).
    public func replayOfflineQueue() async {
        await offlineQueue?.replayNow()
    }

    /// Persists `request` for later replay if the endpoint opted in and the body can be archived.
    private func offlineQueueID<E: Endpoint>(for endpoint: E, request: URLRequest) async -> RequestID? {
        guard let offlineQueue, case .queue(let expiresAfter) = endpoint.offlineBehavior else { return nil }
        if case .multipart = endpoint.body { return nil }  // multipart bodies don't survive archiving
        do {
            return try await offlineQueue.enqueue(request, expiresAfter: expiresAfter)
        } catch {
            // The caller still gets the original network error; this says why it was not queued.
            emit(
                ["offline enqueue failed, request not queued: \(NetworkError.normalize(error).code.rawValue)"],
                level: .error)
            return nil
        }
    }

    /// Runs `operation` through the concurrency queue unless the endpoint opts out. Used by the
    /// response-shape helpers in `NetworkClient+Convenience`.
    func queued<T: Sendable>(
        priority: RequestPriority,
        skipQueue: Bool,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        if skipQueue { return try await operation() }
        return try await queue.enqueue(priority: priority, operation)
    }

    private func dispatch<E: Endpoint>(_ endpoint: E) async throws -> E.Response {
        let run: @Sendable () async throws -> E.Response = { [self] in
            try await deduplicatedPerform(endpoint)
        }
        if endpoint.skipRequestQueue {
            return try await run()
        }
        return try await queue.enqueue(priority: endpoint.priority, run)
    }

    private func deduplicatedPerform<E: Endpoint>(_ endpoint: E) async throws -> E.Response {
        let wantsDedup = (endpoint.deduplicate ?? configuration.enableDeduplication) && endpoint.method.isCacheable
        let decode: @Sendable (Data, HTTPURLResponse, JSONDecoder) throws -> E.Response = { data, response, decoder in
            try endpoint.decode(data, response: response, using: decoder)
        }
        guard wantsDedup else {
            return try await perform(endpoint, decode: decode)
        }
        // The key must reflect the credentials the request will carry, so authorize before keying.
        // Any failure here is left for `perform` to surface through the normal pipeline.
        guard
            var request = try? RequestBuilder.build(
                endpoint: endpoint, environment: configuration.environment, configuration: configuration
            )
        else {
            return try await perform(endpoint, decode: decode)
        }
        do {
            try await authorize(&request, for: endpoint)
        } catch {
            return try await perform(endpoint, decode: decode)
        }
        return try await deduplicator.result(for: DeduplicationKey.make(request)) { [self] in
            try await perform(endpoint, decode: decode)
        }
    }

    /// The shared pipeline. `decode` runs only on a 2xx/304 response; all failure mapping happens
    /// here, and retryable failures are re-attempted per the effective ``RetryPolicy`` with backoff
    /// waits routed through ``NetworkConfiguration/clock``. The 401 → refresh → retry hop lives
    /// inside `execute` and does not consume a retry attempt.
    func perform<E: Endpoint, T: Sendable>(
        _ endpoint: E,
        decode: @escaping @Sendable (Data, HTTPURLResponse, JSONDecoder) throws -> T
    ) async throws -> T {
        if Task.isCancelled { throw NetworkError.cancelled }
        let requestID = RequestID()
        let policy = endpoint.retryPolicy ?? configuration.retry
        var attempt = 1

        await configuration.metrics.record(.requestStarted(requestID))

        while true {
            do {
                let result = try await execute(
                    endpoint, requestID: requestID, interceptorRetries: 0, decode: decode
                )
                await tokenManager?.forget(requestID)
                return result
            } catch {
                let networkError = NetworkError.normalize(error)
                let decision = RetryDecision.evaluate(
                    policy: policy,
                    method: endpoint.method,
                    attempt: attempt,
                    error: networkError
                )
                guard case .retry(let delay) = decision, !Task.isCancelled else {
                    await tokenManager?.forget(requestID)
                    throw networkError
                }
                attempt += 1
                await configuration.metrics.record(.retry(requestID, attempt: attempt))
                do {
                    try await configuration.clock.sleep(for: .seconds(delay))
                } catch {
                    await tokenManager?.forget(requestID)
                    throw NetworkError.cancelled
                }
            }
        }
    }

    // The composition root: one linear pass through build -> cache-read -> auth -> request
    // interceptors -> transport -> status map -> 304 handling -> response interceptors ->
    // cache-write -> decode. Splitting it hides that pipeline across call sites for no real gain.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func execute<E: Endpoint, T: Sendable>(
        _ endpoint: E,
        requestID: RequestID,
        interceptorRetries: Int,
        bypassCacheRead: Bool = false,
        decode: @escaping @Sendable (Data, HTTPURLResponse, JSONDecoder) throws -> T
    ) async throws -> T {
        let anyEndpoint = AnyEndpoint(endpoint)

        var urlRequest = try RequestBuilder.build(
            endpoint: endpoint,
            environment: configuration.environment,
            configuration: configuration
        )
        try await authorize(&urlRequest, for: endpoint)
        urlRequest = try await interceptors.adapt(urlRequest, for: anyEndpoint)

        // MARK: cache read
        let policy = endpoint.cachePolicy ?? configuration.cache.defaultPolicy
        let cache = (endpoint.method.isCacheable && policy != .ignoreCache) ? configuration.cache.store : nil
        let cacheKey = CacheKey.make(
            method: endpoint.method.rawValue,
            url: urlRequest.url,
            authorization: urlRequest.value(forHTTPHeaderField: "Authorization")
        )
        var storedEntry: CachedResponse?

        if let cache, policy.readsCache, !bypassCacheRead {
            storedEntry = await cache.value(forKey: cacheKey)
            if let storedEntry {
                if policy == .staleWhileRevalidate {
                    revalidateInBackground(endpoint, decode: decode)
                    return try decodeCached(storedEntry, endpoint: endpoint, request: urlRequest, decode: decode)
                }
                if storedEntry.isFresh(ttl: configuration.cache.defaultTTL),
                    policy == .cacheFirst || policy == .cacheOnly
                {
                    return try decodeCached(storedEntry, endpoint: endpoint, request: urlRequest, decode: decode)
                }
                if let etag = storedEntry.etag {
                    urlRequest.setValue(etag, forHTTPHeaderField: "If-None-Match")
                }
            } else if policy == .cacheOnly {
                throw NetworkError.offline
            }
        }

        let started = configuration.clock.now()
        emit(logFormatter.requestLines(urlRequest, endpoint: anyEndpoint, level: logLevel), level: .basic)

        let rawData: Data
        let response: HTTPURLResponse
        do {
            (rawData, response) = try await transport.data(for: urlRequest)
        } catch {
            let mapped = NetworkError.normalize(error)
            if let storedEntry, policy == .networkFirst || policy == .cacheFirst {
                emit(["\u{2190} serving cached response (network failed: \(mapped.code.rawValue))"], level: .basic)
                return try decodeCached(storedEntry, endpoint: endpoint, request: urlRequest, decode: decode)
            }
            if mapped.code == .noInternet, let queued = await offlineQueueID(for: endpoint, request: urlRequest) {
                await recordFailure(mapped, requestID: requestID, status: nil, since: started)
                throw NetworkError.offlineQueued(queued)
            }
            await recordFailure(mapped, requestID: requestID, status: nil, since: started)
            throw mapped
        }

        // 304 Not Modified — the cached body is still current.
        if response.statusCode == 304, let storedEntry {
            var refreshed = storedEntry
            refreshed.storedAt = Date()
            await cache?.setValue(refreshed, forKey: cacheKey)
            await configuration.metrics.record(
                .success(requestID, duration: elapsed(since: started), status: 304)
            )
            emit(["\u{2190} 304 (\(Int(elapsed(since: started).components.seconds * 1000))ms) — cached"], level: .basic)
            return try decodeCached(refreshed, endpoint: endpoint, request: urlRequest, decode: decode)
        }

        var context = ResponseContext(
            statusCode: response.statusCode,
            headers: HTTPHeaders(response.allHeaderFields),
            data: rawData,
            request: urlRequest
        )

        switch try await interceptors.resolve(context, for: anyEndpoint) {
        case .proceed(let body):
            context = ResponseContext(
                statusCode: context.statusCode, headers: context.headers, data: body, request: urlRequest
            )
        case .fail(let error):
            await recordFailure(error, requestID: requestID, status: context.statusCode, since: started)
            throw error
        case .retry(let after) where interceptorRetries < 2:
            try await configuration.clock.sleep(for: .seconds(after))
            return try await execute(
                endpoint, requestID: requestID, interceptorRetries: interceptorRetries + 1,
                bypassCacheRead: true, decode: decode
            )
        case .retry:
            break  // interceptor-retry cap reached — proceed with the response we have
        }

        if let error = StatusCodeMapper.map(context: context, errorMapper: configuration.errorMapper) {
            if error.code == .unauthorized, endpoint.authentication.isAuthenticated, let tokenManager {
                do {
                    // Throws `.sessionExpired` on the second 401 for this request — no infinite loop.
                    _ = try await tokenManager.refreshedToken(forRetryOf: requestID)
                    await configuration.metrics.record(.tokenRefresh(success: true))
                } catch {
                    await configuration.metrics.record(.tokenRefresh(success: false))
                    await recordFailure(
                        NetworkError.normalize(error), requestID: requestID, status: nil, since: started
                    )
                    throw error
                }
                return try await execute(
                    endpoint, requestID: requestID, interceptorRetries: interceptorRetries,
                    bypassCacheRead: true, decode: decode
                )
            }
            await recordFailure(error, requestID: requestID, status: context.statusCode, since: started)
            throw error
        }

        // MARK: cache write
        if let cache, policy.writesCache, HTTPStatus.isSuccess(context.statusCode) {
            let cacheControl = CacheControl(headers: context.headers)
            if !cacheControl.noStore {
                await cache.setValue(
                    CachedResponse(
                        data: context.data ?? Data(),
                        headers: context.headers.removingCredentials(also: configuration.redactedHeaders),
                        statusCode: context.statusCode,
                        etag: context.headers["ETag"],
                        maxAge: cacheControl.mustRevalidate ? 0 : cacheControl.maxAge
                    ),
                    forKey: cacheKey
                )
            }
        }

        let decoder = endpoint.decoder ?? configuration.defaultDecoder
        do {
            let value = try decode(context.data ?? Data(), response, decoder)
            await configuration.metrics.record(
                .success(requestID, duration: elapsed(since: started), status: context.statusCode)
            )
            emit(
                logFormatter.responseLines(context, duration: elapsed(since: started), level: logLevel),
                level: .basic
            )
            return value
        } catch let error as NetworkError {
            let mapped: NetworkError
            if case .decoding(let underlying, nil) = error {
                mapped = .decoding(underlying: underlying, context)
            } else {
                mapped = error
            }
            await recordFailure(mapped, requestID: requestID, status: context.statusCode, since: started)
            throw mapped
        } catch {
            let mapped = NetworkError.decoding(underlying: asSendableError(error), context)
            await recordFailure(mapped, requestID: requestID, status: context.statusCode, since: started)
            throw mapped
        }
    }

    /// Decodes a cached entry as if it had just come off the wire.
    private func decodeCached<E: Endpoint, T: Sendable>(
        _ entry: CachedResponse,
        endpoint: E,
        request: URLRequest,
        decode: @escaping @Sendable (Data, HTTPURLResponse, JSONDecoder) throws -> T
    ) throws -> T {
        let decoder = endpoint.decoder ?? configuration.defaultDecoder
        let url = request.url ?? URL(string: "https://cache.invalid")!
        let response = HTTPURLResponse(
            url: url, statusCode: entry.statusCode, httpVersion: "HTTP/1.1",
            headerFields: entry.headers.dictionary
        )!
        do {
            return try decode(entry.data, response, decoder)
        } catch let error as NetworkError {
            throw error
        } catch {
            throw NetworkError.decoding(
                underlying: asSendableError(error),
                ResponseContext(
                    statusCode: entry.statusCode, headers: entry.headers, data: entry.data, request: request)
            )
        }
    }

}
