import Foundation

/// Collects the Explore cards the viewer saw and logs them in batches, each card once per ranking.
@MainActor
final class ViewedCards {
    /// How many waiting cards send a batch without waiting for ``delay``.
    static let batchSize = 20
    /// The most cards the API takes in one batch.
    static let batchLimit = 100
    /// The most cards kept waiting while batches fail; the oldest go first.
    static let waitingLimit = 500

    private struct View: Hashable {
        let requestID: String
        let productID: String
    }

    private let send: (_ productIDs: [String], _ requestID: String) async throws -> Void
    private let capture: (AnalyticsEvent, [String: Int]) -> Void
    private let delay: Duration
    private var seen = Set<View>()
    private var waiting: [View] = []
    private var timer: Task<Void, Never>?
    private var sending: Task<Void, Never>?

    /// - Parameters:
    ///   - delay: How long a card waits for others before its batch is sent.
    ///   - send: Logs a batch of products from one ranking.
    ///   - capture: Sends the analytics event for a logged batch, with only its size.
    init(
        delay: Duration = .seconds(5),
        send: @escaping (_ productIDs: [String], _ requestID: String) async throws -> Void,
        capture: @escaping (AnalyticsEvent, [String: Int]) -> Void = { Analytics.capture($0, properties: $1) }
    ) {
        self.delay = delay
        self.send = send
        self.capture = capture
    }

    /// Adds a card that was on screen. A card already seen in the same ranking is ignored.
    ///
    /// - Parameters:
    ///   - productID: The card's product.
    ///   - requestID: The ranking it came from.
    func record(_ productID: String, requestID: String) {
        let view = View(requestID: requestID, productID: productID)
        guard seen.insert(view).inserted else { return }
        waiting.append(view)
        if waiting.count % Self.batchSize == 0 {
            Task { await flush() }
        } else if timer == nil {
            timer = Task { [weak self, delay] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.flush()
            }
        }
    }

    /// Sends every waiting card now, one batch per ranking and at most ``batchLimit`` cards each.
    ///
    /// Returns once they are logged or a batch failed; a failed batch goes back to waiting and is sent with the next
    /// one. Cancelling the caller doesn't cancel the batches.
    func flush() async {
        timer?.cancel()
        timer = nil
        let task = sending ?? Task { await sendWaiting() }
        sending = task
        await task.value
    }

    private func sendWaiting() async {
        defer { sending = nil }
        while let requestID = waiting.first?.requestID {
            let batch = Array(waiting.filter { $0.requestID == requestID }.prefix(Self.batchLimit))
            let sent = Set(batch)
            waiting.removeAll { sent.contains($0) }
            do {
                try await send(batch.map(\.productID), requestID)
                capture(.exploreCardViewed, ["count": batch.count])
            } catch {
                waiting = Array((batch + waiting).suffix(Self.waitingLimit))
                return
            }
        }
    }
}
