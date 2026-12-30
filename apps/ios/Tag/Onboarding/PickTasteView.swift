import DesignTokens
import SwiftUI

/// Pick your taste: styles, an optional browse lean, and categories, with a 5+ counter. At the accessibility text sizes
/// the title scrolls with the chips, so neither is cut off.
struct PickTasteView: View {
    @Environment(SessionModel.self) private var session
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var model: PickTasteModel

    init(backend: any AccountBackend) {
        _model = State(initialValue: PickTasteModel(backend: backend))
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                if textSize.isAccessibilitySize {
                    ScrollView {
                        header
                        content { TastePicks(model: model) }
                    }
                } else {
                    header
                    content { ScrollView { TastePicks(model: model) } }
                }
                footer
            }
        }
        .task { await model.load() }
    }

    private var header: some View {
        OnboardingHeader(
            screen: .pickTaste,
            title: "What's your style?",
            message: "Pick 5 or more — scroll for lots more. This shapes Explore, and it keeps learning from what you save."
        ) {
            session.showOnboardingStep(.profile)
        }
    }

    @ViewBuilder private func content(@ViewBuilder picks: () -> some View) -> some View {
        if let error = model.loadError {
            RetryView(message: error) { Task { await model.load() } }
                .frame(maxHeight: .infinity)
        } else if model.isLoading {
            ProgressView().tint(Theme.colors.muted)
                .frame(maxHeight: .infinity)
        } else {
            picks()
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
