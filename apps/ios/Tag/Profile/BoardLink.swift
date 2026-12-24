import Foundation

/// A board's web link for the Share button (Q2): friends open the board, anyone else sees its name and owner only.
enum BoardLink {
    /// The web app's origin from the `TagWebBaseURL` Info.plist key, set by the `TAG_WEB_BASE_URL` build setting.
    static let webBaseURL: URL? = (Bundle.main.object(forInfoDictionaryKey: "TagWebBaseURL") as? String)
        .flatMap { $0.isEmpty ? nil : URL(string: $0) }

    /// The link to a board, or `nil` when the build has no web origin configured.
    ///
    /// - Parameters:
    ///   - boardID: The board's id.
    ///   - base: The web app's origin.
    /// - Returns: `<base>/b/<boardID>`.
    static func url(boardID: String, base: URL? = webBaseURL) -> URL? {
        base?.appending(path: "b").appending(path: boardID)
    }
}
