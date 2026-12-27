import Foundation

/// An invite's web link, `<web origin>/i/<code>` (Tech Spec §8), and its deep link, `tag://i/<code>`.
enum InviteLink {
    /// The link to share, or `nil` when the build has no web origin configured.
    ///
    /// - Parameters:
    ///   - code: The viewer's invite code.
    ///   - base: The web app's origin.
    /// - Returns: `<base>/i/<code>`.
    static func url(code: String, base: URL? = BoardLink.webBaseURL) -> URL? {
        base?.appending(path: "i").appending(path: code)
    }

    /// The code in a link the app was opened with.
    ///
    /// - Parameters:
    ///   - url: Any URL.
    ///   - base: The web app's origin.
    /// - Returns: The code, or `nil` when the URL isn't an invite link.
    static func code(in url: URL, base: URL? = BoardLink.webBaseURL) -> String? {
        let path = url.pathComponents.filter { $0 != "/" }
        let code: String?
        if url.scheme?.lowercased() == AppTab.urlScheme {
            code = url.host()?.lowercased() == "i" && path.count == 1 ? path[0] : nil
        } else if let base, url.scheme?.lowercased() == base.scheme?.lowercased(),
                  url.host()?.lowercased() == base.host()?.lowercased(), url.port == base.port {
            code = path.count == 2 && path[0] == "i" ? path[1] : nil
        } else {
            code = nil
        }
        return code.flatMap { $0.wholeMatch(of: /[A-Za-z0-9]{1,64}/) == nil ? nil : $0 }
    }
}
