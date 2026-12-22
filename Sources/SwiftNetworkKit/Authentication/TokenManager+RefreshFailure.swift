import Foundation

extension TokenManager {
    /// Whether a refresh failed for a reason that says nothing about the refresh token itself
    /// (connectivity, timeout, cancellation, 408, 429, 5xx, an untrusted server), so the stored pair
    /// is worth keeping. Anything unrecognized counts as a rejection.
    static func isTemporaryRefreshFailure(_ error: any Error) -> Bool {
        if case OAuthError.tokenRequestFailed(let status, _) = error {
            return status == 408 || status == 429 || (500...599).contains(status)
        }
        let mapped = NetworkError.normalize(error)
        switch mapped {
        case .cancelled, .sslPinningFailed: return true
        default: return mapped.isRetryable
        }
    }
}
