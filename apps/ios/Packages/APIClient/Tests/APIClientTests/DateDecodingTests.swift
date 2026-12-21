import Foundation
import HTTPTypes
import OpenAPIRuntime
import Testing

@testable import APIClient

private struct JSONTransport: ClientTransport {
    let status: HTTPResponse.Status
    let json: String

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var response = HTTPResponse(status: status)
        response.headerFields[.contentType] = "application/json"
        return (response, HTTPBody(json))
    }
}

private func photoUpload(expiresAt: String) -> String {
    """
    {"key":"u/1/abc","uploadUrl":"https://bucket.test/u/1/abc/original?X-Amz-Signature=x","method":"PUT",
    "headers":{"Content-Type":"image/jpeg","Content-Length":"1024","Cache-Control":"public, max-age=31536000, immutable"},
    "expiresAt":"\(expiresAt)"}
    """
}

@Suite struct DateDecodingTests {
    @Test(arguments: ["2026-12-20T21:54:00.123Z", "2026-12-20T21:54:00Z"])
    func decodesThePhotoUploadsExpiry(_ expiresAt: String) async throws {
        let transport = JSONTransport(status: .created, json: photoUpload(expiresAt: expiresAt))
        let client = TagAPI.client(serverURL: URL(string: "http://api.test")!, transport: transport)

        let output = try await client.postPhoto(body: .json(.init(contentLength: 1024, contentType: .imageJpeg)))

        let upload = try output.created.body.json
        #expect(upload.key == "u/1/abc")
        #expect(upload.headers.additionalProperties["Content-Length"] == "1024")
        #expect(abs(upload.expiresAt.timeIntervalSince1970 - 1_797_803_640) < 1)
    }
}
