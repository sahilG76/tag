import Observation

/// One value kept in step with the server: the value the server last confirmed, plus the value the person wants now.
///
/// Writes run one at a time. Each sends the latest wanted value and takes the server's answer as confirmed, so
/// rapid changes end on the last one. A failed write drops only its own wanted value, never a newer one, and leaves
/// the server's value unknown: it may have applied the write, so the next wanted value is always sent.
@MainActor
@Observable
final class LatestWrite<Value: Equatable & Sendable> {
    /// What the server last said, shown while nothing is wanted.
    private(set) var confirmed: Value
    /// Whether ``confirmed`` is known to match the server; false after a write failed.
    private(set) var isConfirmedKnown = true
    /// What the person asked for and the server hasn't confirmed yet.
    private(set) var wanted: Value?
    /// Goes up with every request, so a read that started before one can tell it is stale.
    private(set) var version = 0

    @ObservationIgnored private var writing = false

    init(confirmed: Value) {
        self.confirmed = confirmed
    }

    /// The value to show: the wanted one while it is pending, else the confirmed one.
    var current: Value { wanted ?? confirmed }

    /// Whether a write is pending or running.
    var isPending: Bool { wanted != nil || writing }

    /// Takes a value the server reported in a read, unless a write was asked for since the read started.
    ///
    /// - Parameters:
    ///   - value: The value from the read.
    ///   - startVersion: ``version`` when the read started.
    func applyRead(_ value: Value, startedAt startVersion: Int) {
        guard startVersion == version, !isPending else { return }
        confirmed = value
        isConfirmedKnown = true
    }

    /// Asks for a value and writes it, one write at a time.
    ///
    /// While a write is running, this only records the newest value; the running write sends it next. A value equal
    /// to the confirmed one is skipped only while the confirmed value is known.
    ///
    /// - Parameters:
    ///   - value: The value the person wants.
    ///   - send: Writes a value and returns the value the server answers with.
    ///   - failed: Told the value whose write failed, after its wanted value was dropped. Not called when a newer
    ///     value replaced it.
    func request(_ value: Value, send: @escaping (Value) async throws -> Value, failed: @escaping (Value, any Error) -> Void) async {
        version += 1
        wanted = value
        guard !writing else { return }
        writing = true
        defer { writing = false }
        while let target = wanted {
            if isConfirmedKnown, target == confirmed {
                wanted = nil
                break
            }
            do {
                confirmed = try await send(target)
                isConfirmedKnown = true
                if wanted == target { wanted = nil }
            } catch {
                isConfirmedKnown = false
                guard wanted == target else { continue }
                wanted = nil
                failed(target, error)
            }
        }
    }
}
