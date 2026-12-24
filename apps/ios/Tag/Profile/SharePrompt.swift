import Foundation

/// The one-time "Share with friends?" prompt after the first Tag lands in the first board (Q6), remembered on the
/// device per account.
struct SharePrompt {
    /// The `UserDefaults` key prefix; the account id follows it.
    static let offeredKeyPrefix = "profile.sharePromptOffered."

    let defaults: UserDefaults
    /// The signed-in account, or `nil` when there is none and the prompt never shows.
    let accountID: String?

    init(accountID: String?, defaults: UserDefaults = .standard) {
        self.accountID = accountID
        self.defaults = defaults
    }

    /// Whether this account has passed the point where the prompt applies.
    var isSettled: Bool {
        guard let key else { return true }
        return defaults.bool(forKey: key)
    }

    /// Whether to offer the prompt now, settling it for this account when the moment has come or gone.
    ///
    /// - Parameters:
    ///   - board: The board after its Tags were added.
    ///   - previousCount: How many Tags it held before.
    ///   - otherBoardsHoldTags: Whether any other board of the account holds Tags, so this isn't the first.
    /// - Returns: `true` when a private board just got the account's first Tags on any board.
    func offer(for board: BoardSummary, previousCount: Int, otherBoardsHoldTags: () async throws -> Bool) async -> Bool {
        guard let key, !isSettled, previousCount == 0, board.tagCount > 0 else { return false }
        guard let others = try? await otherBoardsHoldTags() else { return false }
        defaults.set(true, forKey: key)
        return !others && board.visibility == .private
    }

    private var key: String? {
        accountID.map { Self.offeredKeyPrefix + $0 }
    }
}
