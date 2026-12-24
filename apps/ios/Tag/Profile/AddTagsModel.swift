import Foundation
import Observation

/// The Add Tags picker: the viewer's Tags to pick from, minus the ones already on the board, filtered by a search.
@MainActor
@Observable
final class AddTagsModel {
    let tags: SavedTagsModel
    /// The search text; matches a Tag's title or store.
    var query = ""
    /// The picked Tags, in the order they were picked.
    private(set) var selection: [String] = []

    @ObservationIgnored private let boardID: String

    /// - Parameters:
    ///   - boardID: The board the picked Tags go on.
    ///   - backend: The boards API.
    init(boardID: String, backend: any BoardsBackend) {
        self.boardID = boardID
        tags = SavedTagsModel(backend: backend)
    }

    /// The Tags to show: not on this board yet, matching the search.
    var candidates: [SavedTag] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return tags.tags.filter { tag in
            !tag.boardIDs.contains(boardID)
                && (needle.isEmpty
                    || tag.product.title.localizedStandardContains(needle)
                    || tag.product.store.localizedStandardContains(needle))
        }
    }

    /// Whether more Tags may still match: the list has pages left to load.
    var mayHaveMore: Bool { tags.hasMore }

    /// Loads the first page, then more pages until some Tags can be picked or none are left.
    func load() async {
        await tags.load()
        await fillCandidates()
    }

    /// Loads pages until some Tags can be picked or none are left, for the current search too.
    func fillCandidates() async {
        while candidates.isEmpty, tags.hasMore, !Task.isCancelled {
            guard await tags.loadMore() else { return }
        }
    }

    /// Whether a Tag is picked.
    func isSelected(_ tagID: String) -> Bool {
        selection.contains(tagID)
    }

    /// Picks a Tag, or un-picks it when it is picked.
    func toggle(_ tagID: String) {
        if let index = selection.firstIndex(of: tagID) {
            selection.remove(at: index)
        } else {
            selection.append(tagID)
        }
    }

    /// The picked Tags, in the order they were picked.
    var selectedTags: [SavedTag] {
        let byID = Dictionary(tags.tags.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return selection.compactMap { byID[$0] }
    }

    /// The add button's title: `Add 3`, or `Select Tags to add` with nothing picked.
    var addTitle: String {
        selection.isEmpty ? "Select Tags to add" : "Add \(selection.count)"
    }
}
