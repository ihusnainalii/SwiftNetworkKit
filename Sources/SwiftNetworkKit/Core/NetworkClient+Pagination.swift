import Foundation

extension NetworkClient {

    /// Streams a paginated endpoint page by page. Each element is one page's items; the stream
    /// finishes when ``PaginatedEndpoint/nextPage(after:)`` returns `nil`, and honors task
    /// cancellation.
    ///
    /// - Parameter maxPages: a safety cap against a server that always returns a next page.
    ///   Exceeding it finishes the stream (with a `.error`-level log line) rather than looping forever.
    public func paginate<E: PaginatedEndpoint>(
        _ endpoint: E,
        maxPages: Int = 1000
    ) -> AsyncThrowingStream<[E.Item], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var current: E? = endpoint
                var pageCount = 0
                do {
                    while let page = current {
                        if Task.isCancelled { break }
                        if pageCount >= maxPages {
                            logPageLimit(maxPages, path: page.path)
                            break
                        }
                        let response = try await request(page)
                        continuation.yield(page.items(from: response))
                        pageCount += 1
                        current = page.nextPage(after: response)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Collects the pages into one array, optionally stopping once `max` items are collected. Pages are
    /// requested one at a time, so none is fetched past the one that reaches `max`.
    ///
    /// - Parameter maxPages: a safety cap against a server that always returns a next page. Unlike
    ///   ``paginate(_:maxPages:)``, hitting it throws (`.unknown`) instead of returning a partial array
    ///   that looks complete.
    public func collectAll<E: PaginatedEndpoint>(
        _ endpoint: E,
        max: Int? = nil,
        maxPages: Int = 1000
    ) async throws -> [E.Item] {
        var all: [E.Item] = []
        var current: E? = endpoint
        var pageCount = 0
        while let page = current {
            if Task.isCancelled { throw NetworkError.cancelled }
            if pageCount >= maxPages {
                logPageLimit(maxPages, path: page.path)
                throw NetworkError.unknown(underlying: PageLimitReached(maxPages: maxPages))
            }
            let response = try await request(page)
            all.append(contentsOf: page.items(from: response))
            if let max, all.count >= max { return Array(all.prefix(max)) }
            pageCount += 1
            current = page.nextPage(after: response)
        }
        return all
    }

    private func logPageLimit(_ maxPages: Int, path: String) {
        emit(["\u{2190} pagination stopped at maxPages=\(maxPages) for \(path)"], level: .error)
    }
}
