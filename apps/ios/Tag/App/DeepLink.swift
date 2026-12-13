import Foundation

extension AppTab {
    /// The URL scheme registered in `Info.plist` for deep links, e.g. `tag://explore`.
    static let urlScheme = "tag"

    /// The tab a deep link opens, named as in `docs/feature-map.md`.
    ///
    /// - Parameter url: A deep link: `tag://friends`, `tag://explore` or `tag://profile`, case-insensitive.
    init?(deepLink url: URL) {
        guard url.scheme?.lowercased() == Self.urlScheme, let host = url.host()?.lowercased() else { return nil }
        switch host {
        case "friends": self = .friends
        case "explore": self = .explore
        case "profile": self = .profile
        default: return nil
        }
    }
}
