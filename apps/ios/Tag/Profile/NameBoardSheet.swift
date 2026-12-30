import DesignTokens
import SwiftUI

/// The Name board sheet: name a new board, which starts private. The sheet grows with its text, and scrolls when that is
/// taller than the screen.
struct NameBoardSheet: View {
    /// Creates the board; returns whether it was made, closing the sheet when it was.
    let create: (String) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var creating = false
    @State private var failed = false
    @State private var contentHeight = Self.minHeight
    @FocusState private var focused: Bool

    private static let minHeight: CGFloat = 300

    /// The most UTF-16 code units a board name may have, as the API counts them.
    static let maxLength = 60

    /// Cuts a name to ``maxLength`` UTF-16 code units without splitting a character.
    ///
    /// - Parameter name: The name as typed.
    /// - Returns: The longest leading run of whole characters that fits.
    static func limited(_ name: String) -> String {
        guard name.utf16.count > maxLength else { return name }
        var result = ""
        for character in name {
            guard result.utf16.count + character.utf16.count <= maxLength else { break }
            result.append(character)
        }
        return result
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Theme.colors.surface)
        .presentationDetents([.height(max(contentHeight, Self.minHeight))])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.colors.surface)
        .onAppear { focused = true }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Name your board")
                .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .accessibilityAddTraits(.isHeader)
            TextField("Board name", text: $name)
                .font(.custom(Theme.Typography.family, size: 16))
                .foregroundStyle(Theme.colors.text)
                .tint(Theme.colors.lavender)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .submitLabel(.done)
                .onSubmit(submit)
                .onChange(of: name) { _, value in
                    let limited = Self.limited(value)
                    if limited != value { name = limited }
                    failed = false
                }
                .padding(.horizontal, 14)
                .padding(.vertical, Theme.Spacing.space1)
                .frame(minHeight: 52)
                .background(Theme.colors.ground, in: .rect(cornerRadius: Theme.Radius.md))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.md).strokeBorder(Theme.colors.text, lineWidth: 1.5))
            if failed {
                Text("Couldn't create the board — try again")
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.redText)
            } else {
                Text("Starts private. Switch it to friends whenever you're ready.")
                    .font(Theme.Typography.caption.font)
                    .foregroundStyle(Theme.colors.muted)
            }
            Button(action: submit) {
                Group {
                    if creating {
                        ProgressView().tint(Theme.colors.ink)
                    } else {
                        Text("Create board")
                    }
                }
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(trimmed.isEmpty ? Theme.colors.muted : Theme.colors.ink)
                .padding(.vertical, Theme.Spacing.space1)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(trimmed.isEmpty ? Theme.colors.line : Theme.colors.lavender, in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty || creating)
        }
        .padding(.horizontal, 20)
        .padding(.top, Theme.Spacing.space6)
        .padding(.bottom, Theme.Spacing.space4)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
    }

    private func submit() {
        guard !trimmed.isEmpty, !creating else { return }
        creating = true
        Task {
            if await create(trimmed) {
                dismiss()
            } else {
                creating = false
                failed = true
            }
        }
    }
}
