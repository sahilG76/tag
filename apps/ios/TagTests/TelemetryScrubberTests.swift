import Foundation
import SentrySwift
import Testing

@testable import Tag

@Suite struct TelemetryScrubberTests {
    private let options: Options

    init() {
        options = Options()
        Monitoring.configure(options, dsn: "https://key@example.com/1")
    }

    @Test(arguments: [
        ("https://api.tag.example/v1/me/search?q=red%20dress", "https://api.tag.example/v1/me/search"),
        ("GET https://api.tag.example/v1/search?q=linen&sort=newest failed", "GET https://api.tag.example/v1/search failed"),
        ("https://api.tag.example/v1/users/search?q=ava", "https://api.tag.example/v1/users/search"),
        ("/v1/anything/new?secret=1", "/v1/anything/new"),
        ("https://tag.example/b/1#part", "https://tag.example/b/1"),
        ("https://api.tag.example/v1/users/ava", "https://api.tag.example/v1/users/{username}"),
        ("https://api.tag.example/v1/users/search.party", "https://api.tag.example/v1/users/{username}"),
        ("https://api.tag.example/v1/users/ava/boards?x=1", "https://api.tag.example/v1/users/{username}/boards"),
        ("https://api.tag.example/v1/usernames/ben.k/available", "https://api.tag.example/v1/usernames/{username}/available"),
        ("https://api.tag.example/v1/usernames/a b?c/available", "https://api.tag.example/v1/usernames/{username}/available"),
        ("GET https://api.tag.example/v1/invites/Xy12", "GET https://api.tag.example/v1/invites/{code}"),
        ("https://tag.example/i/Xy12", "https://tag.example/i/{code}"),
        ("https://api.tag.example/v1/boards/b1/items", "https://api.tag.example/v1/boards/b1/items"),
        ("Is it linen? Yes", "Is it linen? Yes"),
    ])
    func scrubsURLsInText(text: String, scrubbed: String) {
        #expect(TelemetryScrubber.scrub(text) == scrubbed)
    }

    @Test func scrubsABreadcrumb() throws {
        let crumb = Breadcrumb(level: .info, category: "http")
        crumb.message = "GET https://api.tag.example/v1/search?q=linen"
        crumb.setData(value: "https://api.tag.example/v1/usernames/ava/available", key: "url")
        crumb.setData(value: "q=linen", key: "http.query")
        crumb.setData(value: "top", key: "http.fragment")
        crumb.setData(value: 200, key: "status_code")
        crumb.setData(value: ["from": "https://api.tag.example/v1/me/search?q=linen"], key: "nested")

        let sent = try #require(options.beforeBreadcrumb?(crumb))

        #expect(sent.message == "GET https://api.tag.example/v1/search")
        #expect(sent.data?["url"] as? String == "https://api.tag.example/v1/usernames/{username}/available")
        #expect(sent.data?["http.query"] == nil)
        #expect(sent.data?["http.fragment"] == nil)
        #expect(sent.data?["status_code"] as? Int == 200)
        #expect(sent.data?["nested"] as? [String: String] == ["from": "https://api.tag.example/v1/me/search"])
    }

    @Test func scrubsASpan() throws {
        let span = SentrySDK.startTransaction(
            transactionContext: TransactionContext(name: "Profile", operation: "test", sampled: .yes, sampleRate: nil, sampleRand: nil)
        )
        span.spanDescription = "GET https://api.tag.example/v1/users/ava?q=linen"
        span.setData(value: "https://api.tag.example/v1/users/ava", key: "url")
        span.setData(value: "q=linen", key: "http.query")
        span.setData(value: "GET", key: "http.request.method")
        try #require(span.data["http.query"] as? String == "q=linen")

        let sent = try #require(options.beforeSendSpan?(span))

        #expect(sent.spanDescription == "GET https://api.tag.example/v1/users/{username}")
        #expect(sent.data["url"] as? String == "https://api.tag.example/v1/users/{username}")
        #expect(sent.data["http.query"] == nil)
        #expect(sent.data["http.request.method"] as? String == "GET")
    }

    @Test func scrubsAnEvent() throws {
        let request = SentryRequest()
        request.url = "https://api.tag.example/v1/invites/Xy12"
        request.queryString = "q=linen"
        request.fragment = "top"
        let crumb = Breadcrumb(level: .info, category: "http")
        crumb.setData(value: "q=linen", key: "http.query")
        let event = Event(level: .error)
        event.request = request
        event.transaction = "GET /v1/users/ava?q=linen"
        event.message = SentryMessage(formatted: "Failed https://api.tag.example/v1/search?q=linen")
        event.exceptions = [Exception(value: "https://api.tag.example/v1/search?q=linen", type: "Failed")]
        event.breadcrumbs = [crumb]
        event.extra = ["url": URL(string: "https://api.tag.example/v1/search?q=linen")!]
        event.context = ["error": ["urls": ["https://api.tag.example/v1/search?q=linen"], "http.query": "q=linen"]]

        let sent = try #require(options.beforeSend?(event))

        #expect(sent.request?.url == "https://api.tag.example/v1/invites/{code}")
        #expect(sent.request?.queryString == nil)
        #expect(sent.request?.fragment == nil)
        #expect(sent.transaction == "GET /v1/users/{username}")
        #expect(sent.message?.formatted == "Failed https://api.tag.example/v1/search")
        #expect(sent.exceptions?.first?.value == "https://api.tag.example/v1/search")
        #expect(sent.breadcrumbs?.first?.data?["http.query"] == nil)
        #expect(sent.extra?["url"] as? String == "https://api.tag.example/v1/search")
        #expect(sent.context?["error"]?["urls"] as? [String] == ["https://api.tag.example/v1/search"])
        #expect(sent.context?["error"]?["http.query"] == nil)
    }

    @Test func scrubsABreadcrumbOffTheMainThread() async throws {
        let hook = try #require(options.beforeBreadcrumb)
        let crumb = Breadcrumb(level: .info, category: "http")
        crumb.message = "GET https://api.tag.example/v1/search?q=linen"

        let sent = try #require(await callOffTheMainThread(hook, with: crumb))

        #expect(sent.message == "GET https://api.tag.example/v1/search")
    }

    @Test func scrubsASpanOffTheMainThread() async throws {
        let hook = try #require(options.beforeSendSpan)
        let span = SentrySDK.startTransaction(
            transactionContext: TransactionContext(name: "Profile", operation: "test", sampled: .yes, sampleRate: nil, sampleRand: nil)
        )
        span.spanDescription = "GET https://api.tag.example/v1/users/ava?q=linen"

        let sent = try #require(await callOffTheMainThread(hook, with: span))

        #expect(sent.spanDescription == "GET https://api.tag.example/v1/users/{username}")
    }

    @Test func scrubsAnEventOffTheMainThread() async throws {
        let hook = try #require(options.beforeSend)
        let event = Event(level: .error)
        event.transaction = "GET /v1/users/ava?q=linen"

        let sent = try #require(await callOffTheMainThread(hook, with: event))

        #expect(sent.transaction == "GET /v1/users/{username}")
    }
}

/// Calls a hook from a background queue, as Sentry does.
///
/// - Parameters:
///   - hook: The hook given to Sentry.
///   - value: What Sentry passes to it.
/// - Returns: What the hook returns.
private func callOffTheMainThread<Value>(_ hook: @escaping (Value) -> Value?, with value: Value) async -> Value? {
    nonisolated(unsafe) let hook = hook
    nonisolated(unsafe) let value = value
    return await withCheckedContinuation { continuation in
        DispatchQueue.global().async { @Sendable in
            nonisolated(unsafe) let result = hook(value)
            continuation.resume(returning: result)
        }
    }
}
