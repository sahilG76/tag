import Foundation

/// A web link someone shared to Tag.
nonisolated struct SharedLink: Equatable {
    /// The store's address: the link's host, with its port when it names one.
    let storeAddress: String

    /// Fails when the URL isn't an `http` or `https` address with a host.
    ///
    /// - Parameter url: The shared URL.
    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host(), !host.isEmpty
        else { return nil }
        storeAddress = url.port.map { "\(host):\($0)" } ?? host
    }
}
