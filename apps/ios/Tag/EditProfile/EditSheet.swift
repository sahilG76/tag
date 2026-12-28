import DesignTokens
import SwiftUI

/// The frame of an editing sheet: its title, Cancel, the content, and Save with its error. With unsaved changes, Cancel
/// asks "Discard your changes?" and a swipe down doesn't close it.
struct EditSheet<Content: View>: View {
    let title: String
    let hasChanges: Bool
    let canSave: Bool
    let isSaving: Bool
    let saveError: String?
    var hint: (text: String, isGood: Bool)?
    @Binding var confirmingDiscard: Bool
    let save: () -> Void
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                content.disabled(isSaving)
                footer
            }
            .background(Theme.colors.ground)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasChanges { confirmingDiscard = true } else { close() }
                    }
                    .disabled(isSaving)
                }
            }
            .alert("Discard your changes?", isPresented: $confirmingDiscard) {
                Button("Discard", role: .destructive, action: close)
                Button("Keep editing", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(hasChanges || isSaving)
        .presentationBackground(Theme.colors.ground)
        .preferredColorScheme(.dark)
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if let hint {
                Text(hint.text)
                    .font(.custom(Theme.Typography.family, size: 13))
                    .foregroundStyle(hint.isGood ? Theme.colors.oliveText : Theme.colors.muted)
                    .contentTransition(.numericText())
            }
            if let saveError { InlineError(message: saveError) }
            OnboardingPrimaryButton(title: "Save", isEnabled: canSave || isSaving, isWorking: isSaving, action: save)
        }
        .padding(.horizontal, Theme.Spacing.space6)
        .padding(.vertical, Theme.Spacing.space4)
        .overlay(alignment: .top) { Rectangle().fill(Theme.colors.line).frame(height: 1) }
    }
}
