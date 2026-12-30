import DesignTokens
import SwiftUI

/// A labeled text field of the profile forms, with an optional error and footnote under it.
struct ProfileField<Input: View>: View {
    private let title: String
    private let optional: Bool
    private let footnote: String?
    private let error: String?
    private let input: Input
    @FocusState private var isFocused: Bool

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
            ProfileFieldBox(isFocused: $isFocused) { input.focused($isFocused) }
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
///
/// The form it's in needs ``SwiftUI/View/keepsUsernameVisible(status:isFocused:)`` on its scroll view.
struct UsernameField: View {
    fileprivate static let scrollID = "username"

    @Binding var username: String
    /// Whether the keyboard is on this field.
    @FocusState.Binding var isFocused: Bool
    let status: MakeProfileModel.UsernameStatus
    /// The username as checked, without its `@`.
    let handle: String
    var suggestionHeight: CGFloat = 36
    /// Fills in a suggestion shown under a taken username.
    let useSuggestion: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Username").font(Theme.Typography.label.font).foregroundStyle(Theme.colors.text)
            ProfileFieldBox(isFocused: $isFocused) {
                Text("@").foregroundStyle(Theme.colors.muted).allowsHitTesting(false)
                TextField("", text: $username, prompt: Text("username").foregroundStyle(Theme.colors.muted))
                    .focused($isFocused)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            statusLine
        }
        .id(Self.scrollID)
    }

    @ViewBuilder private var statusLine: some View {
        switch status {
        case .empty:
            EmptyView()
        case .missing:
            Text(MakeProfileModel.usernameMissingMessage)
                .font(Theme.Typography.label.font)
                .foregroundStyle(Theme.colors.redText)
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

extension View {
    /// Scrolls a form so the username, its message and its suggestions show above the keyboard and the form's button.
    ///
    /// Put it on the form's scroll view. It scrolls when the live check answers, and when the keyboard opens on the field.
    /// - Parameters:
    ///   - status: How the live check of the username went.
    ///   - isFocused: Whether the keyboard is on the ``UsernameField``.
    func keepsUsernameVisible(status: MakeProfileModel.UsernameStatus, isFocused: Bool) -> some View {
        modifier(UsernameVisibility(status: status, isFocused: isFocused))
    }
}

private struct UsernameVisibility: ViewModifier {
    let status: MakeProfileModel.UsernameStatus
    let isFocused: Bool

    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        ScrollViewReader { scroll in
            content
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height = $0 }
                .onChange(of: status) {
                    if isFocused || status.isRefusal { show(scroll) }
                }
                .onChange(of: isFocused) {
                    if isFocused { show(scroll) }
                }
                .onChange(of: height) { old, new in
                    if isFocused, new < old { show(scroll) }
                }
        }
    }

    private func show(_ scroll: ScrollViewProxy) {
        guard status != .empty else { return }
        withAnimation { scroll.scrollTo(UsernameField.scrollID, anchor: UnitPoint(x: 0.5, y: 0.95)) }
    }
}

/// The outlined box around a profile form's text field. It grows with the text size, and a tap anywhere in it opens the
/// keyboard on the field.
struct ProfileFieldBox<Content: View>: View {
    /// Whether the keyboard is on the field in the box, which must be `focused` on this binding too.
    @FocusState.Binding var isFocused: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: Theme.Spacing.space2) { content }
            .font(.custom(Theme.Typography.family, size: 16))
            .foregroundStyle(Theme.colors.text)
            .tint(Theme.colors.lavender)
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.md)
                    .fill(Theme.colors.surface)
                    .onTapGesture { isFocused = true }
                    .accessibilityHidden(true)
            }
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.md)
                    .strokeBorder(Theme.colors.lineStrong)
                    .allowsHitTesting(false)
            }
    }
}
