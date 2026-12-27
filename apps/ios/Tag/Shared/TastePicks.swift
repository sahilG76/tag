import DesignTokens
import SwiftUI

/// The styles, browse lean and categories to pick from, as chips. Pick your taste and Taste picks both show it.
struct TastePicks: View {
    let model: PickTasteModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                section("Styles") { labelChips(model.styles) }
                section("What do you usually browse?", optional: true) {
                    FlowLayout(spacing: Theme.Spacing.space2) {
                        ForEach(PickTasteModel.BrowseOption.allCases) { option in
                            Button(option.rawValue) { model.toggle(option) }
                                .buttonStyle(ChipButtonStyle(isOn: model.browse.contains(option)))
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
