import DesignTokens
import SwiftUI

/// The Compact / Default / Wide switch above a grid of product cards.
struct LayoutPicker: View {
    @Binding var selection: GridLayout

    var body: some View {
        HStack(spacing: 2) {
            ForEach(GridLayout.allCases) { layout in
                let selected = layout == selection
                Button {
                    selection = layout
                } label: {
                    Image(systemName: layout.symbolName)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 38, height: 30)
                        .foregroundStyle(selected ? Theme.colors.ink : Theme.colors.text)
                        .background(selected ? Theme.colors.text : .clear, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(layout.title) layout")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Theme.colors.surfaceRaised, in: .capsule)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

private extension GridLayout {
    var symbolName: String {
        switch self {
        case .compact: "square.grid.3x3"
        case .default: "square.grid.2x2"
        case .wide: "rectangle.grid.1x2"
        }
    }
}
