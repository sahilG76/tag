import Foundation

/// Cookies older builds saved for the API. The app's API session no longer stores or sends any.
enum StoredCookies {
    /// Deletes every cookie saved for production, PR environments and the current API.
    ///
    /// - Parameters:
    ///   - environment: The API the app talks to now, which may be a custom host.
    ///   - storage: Where older builds saved cookies.
    static func removeAPICookies(for environment: APIEnvironment, from storage: HTTPCookieStorage = .shared) {
        let hosts = [APIEnvironment.productionURL.host(), environment.baseURL.host()].compactMap { $0?.lowercased() }
        for cookie in storage.cookies ?? [] {
            let domain = cookie.domain.lowercased().trimmingPrefix(".")
            if hosts.contains(String(domain)) || domain.wholeMatch(of: /api-tag-pr-\d+\.up\.railway\.app/) != nil {
                storage.deleteCookie(cookie)
            }
        }
    }
}
