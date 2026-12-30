import Foundation
import SentrySwift

/// Takes what people type and who they look up out of everything Sentry records about requests.
///
/// Every query string and fragment goes, whatever the endpoint, and usernames and invite codes in paths become
/// placeholders.
nonisolated enum TelemetryScrubber {
    private static let removedKeys: Set<String> = ["http.query", "http.fragment", "url.query", "url.fragment"]

    /// Scrubs a breadcrumb's message and data.
    ///
    /// - Parameter breadcrumb: The breadcrumb about to be recorded.
    /// - Returns: The same breadcrumb, scrubbed.
    static func scrub(_ breadcrumb: Breadcrumb) -> Breadcrumb {
        breadcrumb.message = breadcrumb.message.map(scrub)
        for (key, value) in breadcrumb.data ?? [:] {
            breadcrumb.setData(value: removedKeys.contains(key) ? nil : scrub(value: value), key: key)
        }
        return breadcrumb
    }

    /// Scrubs a span's description, data and tags.
    ///
    /// - Parameter span: The span about to be sent.
    /// - Returns: The same span, scrubbed.
    static func scrub(_ span: any Span) -> any Span {
        span.spanDescription = span.spanDescription.map(scrub)
        for (key, value) in span.data {
            if removedKeys.contains(key) {
                span.removeData(key: key)
            } else {
                span.setData(value: scrub(value: value), key: key)
            }
        }
        for (key, value) in span.tags { span.setTag(value: scrub(value), key: key) }
        return span
    }

    /// Scrubs an error, crash or transaction: its request, name, exceptions, breadcrumbs and attached details.
    ///
    /// - Parameter event: The event about to be sent.
    /// - Returns: The same event, scrubbed.
    static func scrub(_ event: Event) -> Event {
        if let request = event.request {
            request.url = request.url.map(scrub)
            request.queryString = nil
            request.fragment = nil
            request.headers = request.headers?.mapValues(scrub)
        }
        event.transaction = event.transaction.map(scrub)
        if let message = event.message { event.message = SentryMessage(formatted: scrub(message.formatted)) }
        event.exceptions?.forEach { $0.value = $0.value.map(scrub) }
        event.breadcrumbs = event.breadcrumbs?.map(scrub)
        event.tags = event.tags?.mapValues(scrub)
        event.extra = event.extra.map(scrub(details:))
        event.context = event.context?.mapValues(scrub(details:))
        return event
    }

    /// Scrubs every URL and API path in a text.
    ///
    /// - Parameter text: A URL, or text that may hold some, such as `GET https://…`.
    /// - Returns: The text without query strings and fragments, and with placeholders for usernames and invite codes.
    static func scrub(_ text: String) -> String {
        text
            .replacing(/(\/v\d+\/usernames\/).+?(?=\/available)/) { "\($0.1){username}" }
            .replacing(/(\/v\d+\/usernames\/)(?!\{username\})[^\/?#\s]+/) { "\($0.1){username}" }
            .replacing(/(\/v\d+\/users\/)(?!search(?:[\/?#\s]|$))[^\/?#\s]+/) { "\($0.1){username}" }
            .replacing(/(\/v\d+\/invites\/|:\/\/[^\/?#\s]+\/i\/)[^\/?#\s]+/) { "\($0.1){code}" }
            .replacing(/((?:[A-Za-z][A-Za-z0-9+.\-]*:\/\/|\/v\d+\/)[^?#\s]*)[?#]\S*/) { "\($0.1)" }
    }

    private static func scrub(details: [String: Any]) -> [String: Any] {
        details.filter { !removedKeys.contains($0.key) }.mapValues(scrub(value:))
    }

    private static func scrub(value: Any) -> Any {
        switch value {
        case let text as String: scrub(text)
        case let url as URL: scrub(url.absoluteString)
        case let details as [String: Any]: scrub(details: details)
        case let list as [Any]: list.map(scrub(value:))
        default: value
        }
    }
}
