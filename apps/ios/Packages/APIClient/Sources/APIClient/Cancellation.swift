import Foundation
import OpenAPIRuntime

extension TagAPI {
    /// Whether an error from the client means the request was cancelled rather than failed.
    ///
    /// The generated client wraps transport errors in `ClientError`, so a cancelled task surfaces as a
    /// `ClientError` whose underlying error is `CancellationError` or `URLError(.cancelled)`.
    ///
    /// - Parameter error: An error thrown by the client or by the calling task.
    /// - Returns: `true` for `CancellationError`, `URLError(.cancelled)`, or a `ClientError` wrapping either.
    public static func isCancellation(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError:
            true
        case let urlError as URLError:
            urlError.code == .cancelled
        case let clientError as ClientError:
            isCancellation(clientError.underlyingError)
        default:
            false
        }
    }
}
