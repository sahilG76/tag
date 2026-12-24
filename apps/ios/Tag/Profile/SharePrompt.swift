import Foundation

/// The one-time "Share with friends?" prompt after the first Tag lands in a private board (Q6), remembered on the device.
struct SharePrompt {
    /// The `UserDefaults` key recording that the prompt was offered.
    static let offeredKey = "profile.sharePromptOffered"

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether to offer the prompt now, marking it offered when it is.
    ///
    /// - Parameters:
    ///   - board: The board after its Tags were added.
    ///   - previousCount: How many Tags it held before.
    /// - Returns: `true` the first time a private board goes from no Tags to some.
    func offer(for board: BoardSummary, previousCount: Int) -> Bool {
        guard previousCount == 0, board.tagCount > 0, board.visibility == .private,
              !defaults.bool(forKey: Self.offeredKey) else { return false }
        defaults.set(true, forKey: Self.offeredKey)
        return true
    }
}
