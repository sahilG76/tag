import DesignTokens
import SwiftUI

/// The confirm sheet for deleting something: what it deletes, a red button that waits while the delete runs, its error,
/// and Cancel. The sheet is as tall as its content, and scrolls when that is taller than the screen.
///
/// A `check` between the message and the red button asks for something more before `canConfirm` turns the button on.
struct DestructiveConfirmSheet<Check: View>: View {
    let title: String
    let message: String
    /// The red button's title, e.g. `Delete board`.
    let actionTitle: String
    /// Whether the delete is running; the sheet can't be closed until it ends.
    let isWorking: Bool
    /// Why the last try failed, or `nil`.
    let error: String?
    /// Whether the red button is on.
    var canConfirm = true
    let confirm: () -> Void
    @ViewBuilder var check: Check

    @Environment(\.dismiss) private var dismiss
    @State private var contentHeight: CGFloat = 280

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(contentHeight)])
        .presentationBackground(Theme.colors.surface)
        .interactiveDismissDisabled(isWorking)
        .preferredColorScheme(.dark)
    }

    private var content: some View {
        VStack(spacing: Theme.Spacing.space3) {
            Text(title)
                .font(Theme.Typography.heading.font)
                .foregroundStyle(Theme.colors.text)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(Theme.Typography.body.font)
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
            check
                .disabled(isWorking)
            Button(action: confirm) {
                ZStack {
                    Text(actionTitle)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, Theme.Spacing.space4)
                        .opacity(isWorking ? 0 : 1)
                    if isWorking { ProgressView().tint(Theme.colors.onRed) }
                }
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.onRed)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.colors.red, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isWorking || !canConfirm)
            .opacity(canConfirm ? 1 : 0.5)
            .padding(.top, Theme.Spacing.space2)
            if let error {
                Text(error)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.redText)
            }
            Button("Cancel") { dismiss() }
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(isWorking)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Theme.Spacing.space6)
        .frame(maxWidth: .infinity)
    }
}

extension DestructiveConfirmSheet where Check == EmptyView {
    /// A confirm sheet with nothing more to check: its red button is on from the start.
    init(
        title: String, message: String, actionTitle: String, isWorking: Bool, error: String?, confirm: @escaping () -> Void
    ) {
        self.init(
            title: title, message: message, actionTitle: actionTitle, isWorking: isWorking, error: error, confirm: confirm
        ) {
            EmptyView()
        }
    }
}
