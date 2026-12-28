import DesignTokens
import SwiftUI

/// A labeled text field of the profile forms, with an optional error and footnote under it.
struct ProfileField<Input: View>: View {
    private let title: String
    private let optional: Bool
    private let footnote: String?
    private let error: String?
    private let input: Input

    /// - Parameters:
    ///   - title: The label above the field.
    ///   - optional: Whether the label says "optional".
    ///   - footnote: Muted copy under the field.
    ///   - error: Red copy under the field.
    ///   - input: The text field.
    init(_ title: String, optional: Bool = false, footnote: String? = nil, error: String? = nil, @ViewBuilder input: () -> Input) {
        self.title = title
        self.optional = optional
        self.footnote = footnote
        self.error = error
        self.input = input()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 0) {
                Text(title).font(Theme.Typography.label.font).foregroundStyle(Theme.colors.text)
                if optional {
                    Text(" · optional").font(Theme.Typography.caption.font).foregroundStyle(Theme.colors.muted)
                }
            }
            ProfileFieldBox { input }
            if let error {
                Text(error)
                    .font(Theme.Typography.label.font)
                    .foregroundStyle(Theme.colors.redText)
            }
            if let footnote {
                Text(footnote)
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
            }
        }
    }
}

/// The Username field: `@`, the text, and the line under it that says how the live check went.
struct UsernameField: View {
    @Binding var username: String
    let status: MakeProfileModel.UsernameStatus
    /// The username as checked, without its `@`.
    let handle: String
    var suggestionHeight: CGFloat = 36
    /// Fills in a suggestion shown under a taken username.
    let useSuggestion: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Username").font(Theme.Typography.label.font).foregroundStyle(Theme.colors.text)
            ProfileFieldBox {
                Text("@").foregroundStyle(Theme.colors.muted)
                TextField("", text: $username, prompt: Text("username").foregroundStyle(Theme.colors.muted))
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            statusLine
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch status {
        case .empty:
            EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).tint(Theme.colors.muted)
                Text("Checking @\(handle)…")
            }
            .font(Theme.Typography.label.font)
            .foregroundStyle(Theme.colors.muted)
        case .available:
            Label("@\(handle) is available", systemImage: "checkmark")
                .font(Theme.Typography.label.font)
                .foregroundStyle(Theme.colors.oliveText)
        case .taken(let suggestions):
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                Text("@\(handle) is taken")
                    .font(Theme.Typography.label.font)
                    .foregroundStyle(Theme.colors.redText)
                if !suggestions.isEmpty {
                    FlowLayout(spacing: Theme.Spacing.space2) {
                        ForEach(suggestions, id: \.self) { suggestion in
                            Button("@\(suggestion)") { useSuggestion(suggestion) }
                                .buttonStyle(ChipButtonStyle(isOn: false, height: suggestionHeight))
                        }
                    }
                }
            }
        case .invalid:
            Text("Use 3–20 letters, numbers, dots or underscores.")
                .font(Theme.Typography.label.font)
                .foregroundStyle(Theme.colors.redText)
        case .rateLimited:
            Text("Too many checks. Wait a moment and keep typing.")
                .font(Theme.Typography.label.font)
                .foregroundStyle(Theme.colors.redText)
        case .checkFailed:
            Text("Couldn't check @\(handle). Keep typing to try again.")
                .font(Theme.Typography.label.font)
                .foregroundStyle(Theme.colors.redText)
        }
    }
}

/// The outlined box around a profile form's text field. It grows with the text size.
private struct ProfileFieldBox<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: Theme.Spacing.space2) { content }
            .font(.custom(Theme.Typography.family, size: 16))
            .foregroundStyle(Theme.colors.text)
            .tint(Theme.colors.lavender)
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .background(Theme.colors.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).strokeBorder(Theme.colors.lineStrong))
    }
}
