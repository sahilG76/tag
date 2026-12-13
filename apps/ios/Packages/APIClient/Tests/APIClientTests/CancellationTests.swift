import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import APIClient

private struct Failure: Error {}

private func clientError(wrapping underlying: any Error) -> ClientError {
    ClientError(
        operationID: "listDevProducts",
        operationInput: (),
        request: HTTPRequest(method: .get, scheme: "https", authority: "api.test", path: "/v1/dev/products"),
        requestBody: nil,
        baseURL: URL(string: "https://api.test"),
        response: nil,
        responseBody: nil,
        causeDescription: "Transport threw an error.",
        underlyingError: underlying
    )
}

@Suite struct CancellationTests {
    @Test func recognizesCancellationError() {
        #expect(TagAPI.isCancellation(CancellationError()))
    }

    @Test func recognizesCancelledURLError() {
        #expect(TagAPI.isCancellation(URLError(.cancelled)))
    }

    @Test func recognizesWrappedCancellation() {
        #expect(TagAPI.isCancellation(clientError(wrapping: CancellationError())))
        #expect(TagAPI.isCancellation(clientError(wrapping: URLError(.cancelled))))
    }

    @Test func treatsOtherErrorsAsFailures() {
        #expect(!TagAPI.isCancellation(Failure()))
        #expect(!TagAPI.isCancellation(URLError(.timedOut)))
        #expect(!TagAPI.isCancellation(clientError(wrapping: URLError(.notConnectedToInternet))))
    }
}
