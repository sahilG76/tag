import DesignTokens
import SwiftUI

/// The confirm sheet for deleting something: what it deletes, a red button that waits while the delete runs, its error,
/// and Cancel.
struct DestructiveConfirmSheet: View {
    let title: String
    let message: String
    /// The red button's title, e.g. `Delete board`.
    let actionTitle: String
    /// Whether the delete is running; the sheet can't be closed until it ends.
    let isWorking: Bool
    /// Why the last try failed, or `nil`.
    let error: String?
    let confirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Theme.Spacing.space3) {
            Text(title)
                .font(Theme.Typography.heading.font)
                .foregroundStyle(Theme.colors.text)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .font(Theme.Typography.body.font)
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
            Button(action: confirm) {
                ZStack {
                    Text(actionTitle).opacity(isWorking ? 0 : 1)
                    if isWorking { ProgressView().tint(Theme.colors.onRed) }
                }
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.onRed)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.colors.red, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isWorking)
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
        .padding(Theme.Spacing.space6)
        .presentationDetents([.height(320)])
        .presentationBackground(Theme.colors.surface)
        .interactiveDismissDisabled(isWorking)
        .preferredColorScheme(.dark)
    }
}
