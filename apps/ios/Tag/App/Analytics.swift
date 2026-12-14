import Foundation
import PostHog

/// A product analytics event, named as in Tech Spec §9.3.
enum AnalyticsEvent: String, CaseIterable, Sendable {
    // MARK: - Onboarding
    case signedUp = "signed_up"
    case onboardingStepCompleted = "onboarding_step_completed"
    case tasteSaved = "taste_saved"

    // MARK: - Social
    case friendRequestSent = "friend_request_sent"
    case friendRequestAccepted = "friend_request_accepted"

    // MARK: - Boards
    case boardCreated = "board_created"
    case boardVisibilityChanged = "board_visibility_changed"

    // MARK: - Tags
    case tagSaved = "tag_saved"
    case tagRemoved = "tag_removed"

    // MARK: - Discovery
    case exploreCardViewed = "explore_card_viewed"
    case searchPerformed = "search_performed"
    case searchFilterApplied = "search_filter_applied"
    case productDetailOpened = "product_detail_opened"
    case outboundClick = "outbound_click"
    case feedOpened = "feed_opened"
}

/// Product analytics through PostHog. Users are identified by user id only; names, emails and phone numbers are never sent.
enum Analytics {
    /// The `Info.plist` key holding the PostHog project token, set from the `POSTHOG_PROJECT_TOKEN` build setting.
    static let projectTokenKey = "PostHogProjectToken"

    /// PostHog's US cloud.
    static let host = "https://us.i.posthog.com"

    /// Starts PostHog from the project token in `Info.plist`. Does nothing when there is no token or under XCTest.
    ///
    /// Only the events in ``AnalyticsEvent`` are sent: screen views, app lifecycle and push events, session replay, surveys and feature flag preloading are off.
    ///
    /// - Parameters:
    ///   - bundle: The bundle whose `Info.plist` holds the token.
    ///   - environment: The process environment, checked for XCTest.
    static func start(bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let token = AppConfiguration.serviceKey(projectTokenKey, in: bundle.infoDictionary ?? [:], environment: environment) else { return }
        let config = PostHogConfig(projectToken: token, host: host)
        config.captureApplicationLifecycleEvents = false
        config.captureScreenViews = false
        config.capturePushNotificationOpened = false
        config.capturePushNotificationSubscriptions = false
        config.preloadFeatureFlags = false
        config.sessionReplay = false
        config.surveys = false
        PostHogSDK.shared.setup(config)
    }

    /// Links this device's events to a signed-in user.
    ///
    /// - Parameter userID: The user's id. No other user properties are sent.
    static func identify(userID: UUID) {
        PostHogSDK.shared.identify(userID.uuidString.lowercased())
    }

    /// Starts a new anonymous identity, for sign-out and account deletion.
    static func reset() {
        PostHogSDK.shared.reset()
    }

    /// Sends an event.
    ///
    /// - Parameters:
    ///   - event: The event.
    ///   - properties: Details about it, e.g. `["source": "explore"]` for ``AnalyticsEvent/tagSaved``. Never personal details.
    static func capture(_ event: AnalyticsEvent, properties: [String: Any] = [:]) {
        PostHogSDK.shared.capture(event.rawValue, properties: properties)
    }
}
