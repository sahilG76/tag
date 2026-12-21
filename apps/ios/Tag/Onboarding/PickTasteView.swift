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
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    section("Styles") { labelChips(model.styles) }
                    section("What do you usually browse?", optional: true) {
                        FlowLayout(spacing: Theme.Spacing.space2) {
                            ForEach(PickTasteModel.BrowseOption.allCases) { option in
                                let isOn = model.browse.contains(option)
                                Button(option.rawValue) { model.toggle(option) }
                                    .buttonStyle(ChipButtonStyle(isOn: isOn))
                            }
                        }
                        Text("Pick any that apply. A starting lean for Explore, not a filter — it fades as you tag things you like.")
                            .font(Theme.Typography.caption.font)
                            .foregroundStyle(Theme.colors.muted)
                    }
                    section("What you shop for") { labelChips(model.categories) }
                }
                .padding(.horizontal, Theme.Spacing.space6)
                .padding(.vertical, 20)
            }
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

    private func labelChips(_ labels: [TasteLabel]) -> some View {
        FlowLayout(spacing: Theme.Spacing.space2) {
            ForEach(labels) { label in
                Button(label.name) { model.toggle(label) }
                    .buttonStyle(ChipButtonStyle(isOn: model.picked.contains(label.id)))
            }
        }
    }

    private func section(_ title: String, optional: Bool = false, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                Text(title.uppercased())
                    .font(Theme.Typography.overline.font)
                    .tracking(0.7)
                if optional {
                    Text(" · optional").font(Theme.Typography.caption.font)
                }
            }
            .foregroundStyle(Theme.colors.muted)
            .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}
