import DesignTokens
import SwiftUI

/// The search field, with ✕ once there is text. It keeps text exactly as typed. A tap anywhere on the bar starts typing,
/// and its outline is bright only while it has the keyboard.
struct SearchBar: View {
    /// The field's placeholder and VoiceOver label.
    let prompt: String
    @Binding var text: String
    /// Whether the field has the keyboard.
    let typing: FocusState<Bool>.Binding
    /// Runs on the keyboard's Search.
    let submit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.colors.text)
                .accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(Theme.colors.muted))
                .font(.custom(Theme.Typography.family, size: 15))
                .foregroundStyle(Theme.colors.text)
                .tint(Theme.colors.lavender)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused(typing)
                .onSubmit(submit)
            if !text.isEmpty {
                Button {
                    text = ""
                    typing.wrappedValue = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(Theme.colors.text)
                        .frame(width: 26, height: 26)
                        .background(Theme.colors.surfaceRaised, in: .circle)
                        .frame(width: 40, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, text.isEmpty ? 14 : 4)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(Theme.colors.surface, in: .capsule)
        .overlay {
            Capsule().strokeBorder(
                typing.wrappedValue ? Theme.colors.text : Theme.colors.lineStrong, lineWidth: typing.wrappedValue ? 1.5 : 1
            )
        }
        .contentShape(.rect)
        .onTapGesture { typing.wrappedValue = true }
    }
}
