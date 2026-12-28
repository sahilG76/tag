import DesignTokens
import SwiftUI

/// Pick your taste (3 of 4): styles, an optional browse lean, and categories, with a 5+ counter.
struct PickTasteView: View {
    @Environment(SessionModel.self) private var session
    @State private var model: PickTasteModel

    init(backend: any AccountBackend) {
        _model = State(initialValue: PickTasteModel(backend: backend))
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                OnboardingHeader(
                    position: 3,
                    title: "What's your style?",
                    message: "Pick 5 or more — scroll for lots more. This shapes Explore, and it keeps learning from what you save."
                ) {
                    session.showOnboardingStep(.profile)
                }
                content
                footer
            }
        }
        .task { await model.load() }
    }

    @ViewBuilder private var content: some View {
        if let error = model.loadError {
            RetryView(message: error) { Task { await model.load() } }
                .frame(maxHeight: .infinity)
        } else if model.isLoading {
            ProgressView().tint(Theme.colors.muted)
                .frame(maxHeight: .infinity)
        } else {
            TastePicks(model: model)
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            Text(model.counterText)
                .font(.custom(Theme.Typography.family, size: 13))
                .foregroundStyle(model.isValid ? Theme.colors.oliveText : Theme.colors.muted)
                .contentTransition(.numericText())
            if let error = model.saveError { InlineError(message: error) }
            OnboardingPrimaryButton(title: "Continue", isEnabled: model.canContinue, isWorking: model.isSaving) {
                Task {
                    if await model.save() { session.showOnboardingStep(.friends) }
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.top, Theme.Spacing.space4)
        .padding(.bottom, Theme.Spacing.space4)
        .overlay(alignment: .top) { Rectangle().fill(Theme.colors.line).frame(height: 1) }
        .opacity(model.isLoading ? 0 : 1)
    }
}
