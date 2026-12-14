import Testing

@testable import Tag

struct AnalyticsEventTests {
    @Test func namesMatchTheTechSpec() {
        let names = Set(AnalyticsEvent.allCases.map(\.rawValue))
        #expect(names == [
            "signed_up", "onboarding_step_completed", "taste_saved",
            "friend_request_sent", "friend_request_accepted",
            "board_created", "board_visibility_changed",
            "tag_saved", "tag_removed",
            "explore_card_viewed", "search_performed", "search_filter_applied",
            "product_detail_opened", "outbound_click", "feed_opened",
        ])
    }
}
