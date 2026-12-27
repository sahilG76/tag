import DesignTokens
import SwiftUI

/// Taste picks: the chips from onboarding with your current picks on, saved together.
struct EditTasteView: View {
    @State private var model: PickTasteModel
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var confirmingDiscard = false
    private let savedPicks: Set<String>
    private let savedBrowse: Set<PickTasteModel.BrowseOption>
    private let commit: () async -> Bool
    private let close: (Bool) -> Void

    /// - Parameters:
    ///   - model: The picks, starting from the saved ones.
    ///   - savedPicks: The label ids saved now.
    ///   - saveError: Why the last save failed.
    ///   - commit: Saves the picks and returns whether that worked.
    ///   - close: Closes the sheet, told whether the picks were saved.
    init(
        model: PickTasteModel,
        savedPicks: Set<String>,
        saveError: String? = nil,
        commit: @escaping () async -> Bool,
        close: @escaping (Bool) -> Void
    ) {
        _model = State(initialValue: model)
        _saveError = State(initialValue: saveError)
        self.savedPicks = savedPicks
        savedBrowse = model.browse
        self.commit = commit
        self.close = close
    }

    private var hasChanges: Bool { model.picked != savedPicks || model.browse != savedBrowse }

    var body: some View {
        EditSheet(
            title: "Taste picks",
            hasChanges: hasChanges,
            canSave: hasChanges && model.isValid,
            isSaving: isSaving,
            saveError: saveError,
            hint: model.isLoading ? nil : (model.counterText, model.isValid),
            confirmingDiscard: $confirmingDiscard,
            save: save,
            close: { close(false) }
        ) {
            if let error = model.loadError {
                RetryView(message: error) { Task { await model.load() } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.isLoading {
                ProgressView().tint(Theme.colors.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TastePicks(model: model)
            }
        }
        .task { await model.load() }
    }

    private func save() {
        isSaving = true
        saveError = nil
        Task {
            if await commit() {
                close(true)
            } else {
                saveError = PickTasteModel.saveFailedMessage
            }
            isSaving = false
        }
    }
}
