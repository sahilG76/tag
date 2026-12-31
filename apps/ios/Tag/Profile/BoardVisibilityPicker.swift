import DesignTokens
import SwiftUI

/// The Private | Friends choice for a new board, with a line below saying who can see it. The two sit side by side, or
/// one above the other at the accessibility text sizes.
struct BoardVisibilityPicker: View {
    @Binding var selection: BoardVisibility

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: Theme.Spacing.space2))
            : AnyLayout(HStackLayout(spacing: Theme.Spacing.space2))
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            layout {
                ForEach(BoardVisibility.allCases, id: \.self, content: option)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Who can see it")
            Text(selection.choiceCaption)
                .font(Theme.Typography.caption.font)
                .foregroundStyle(Theme.colors.muted)
        }
        .sensoryFeedback(.selection, trigger: selection)
    }

    private func option(_ visibility: BoardVisibility) -> some View {
        let selected = visibility == selection
        return Button {
            selection = visibility
        } label: {
            Label(visibility.cardLabel, systemImage: visibility.symbolName)
                .font(.custom(Theme.Typography.family, size: 15).weight(.bold))
                .foregroundStyle(selected ? Theme.colors.ink : Theme.colors.text)
                .padding(.horizontal, Theme.Spacing.space3)
                .padding(.vertical, Theme.Spacing.space1)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Theme.colors.text : Theme.colors.ground, in: .rect(cornerRadius: Theme.Radius.md))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
