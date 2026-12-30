import DesignTokens
import SwiftUI

/// Your style: the chips from onboarding with your current picks on, saved together.
struct YourStyleView: View {
    @State private var model: PickTasteModel
    @State private var confirmingDiscard = false
    private let close: (Bool) -> Void

    /// - Parameters:
    ///   - backend: Loads and saves the picks.
    ///   - close: Closes the sheet, told whether the picks were saved.
    init(backend: any AccountBackend, close: @escaping (Bool) -> Void) {
        _model = State(initialValue: PickTasteModel(backend: backend, purpose: .editing))
        self.close = close
    }

    var body: some View {
        EditSheet(
            title: "Your style",
            hasChanges: model.hasChanges,
            canSave: model.canContinue,
            isSaving: model.isSaving,
            saveError: model.saveError,
            hint: model.isLoading ? nil : (model.counterText, model.isValid),
            confirmingDiscard: $confirmingDiscard,
            save: { Task { if await model.save() { close(true) } } },
            close: { close(false) }
        ) {
            VStack(spacing: 0) {
                Text("This shapes what you see in Explore.")
                    .font(.custom(Theme.Typography.family, size: 14))
                    .foregroundStyle(Theme.colors.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.space6)
                    .padding(.top, Theme.Spacing.space4)
                    .padding(.bottom, Theme.Spacing.space2)
                picks.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await model.load() }
    }

    @ViewBuilder private var picks: some View {
        if let error = model.loadError {
            RetryView(message: error) { Task { await model.load() } }
        } else if model.isLoading {
            ProgressView().tint(Theme.colors.muted)
        } else {
            ScrollView { TastePicks(model: model) }
        }
    }
}
