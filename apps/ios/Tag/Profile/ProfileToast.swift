import DesignTokens
import SwiftUI

/// A short message at the bottom of a Profile screen: an olive dot for success, a red dot when something failed.
struct ProfileToast: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case success
        case failure
    }

    let id = UUID()
    let message: String
    let kind: Kind

    /// A success toast, e.g. `Added 3 Tags`.
    static func success(_ message: String) -> ProfileToast {
        ProfileToast(message: message, kind: .success)
    }

    /// A failure toast, e.g. `Couldn't save — try again`.
    static func failure(_ message: String) -> ProfileToast {
        ProfileToast(message: message, kind: .failure)
    }
}

/// Shows a ``ProfileToast`` above the tab bar for a few seconds, then clears it.
struct ProfileToastModifier: ViewModifier {
    @Binding var toast: ProfileToast?
    var bottomInset: CGFloat = 0

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let toast {
                HStack(spacing: 10) {
                    Circle()
                        .fill(toast.kind == .success ? Theme.colors.olive : Theme.colors.redText)
                        .frame(width: 10, height: 10)
                    Text(toast.message)
                        .font(.custom(Theme.Typography.family, size: 14))
                        .foregroundStyle(Theme.colors.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, Theme.Spacing.space4)
                .frame(minHeight: 52)
                .background(Theme.colors.surfaceRaised, in: .rect(cornerRadius: 16))
                .padding(.horizontal, Theme.Spacing.space4)
                .padding(.bottom, bottomInset + Theme.Spacing.space3)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently)
                .task(id: toast.id) {
                    AccessibilityNotification.Announcement(toast.message).post()
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    withAnimation { self.toast = nil }
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: toast)
    }
}

extension View {
    /// Shows `toast` at the bottom, clearing it after a few seconds.
    ///
    /// - Parameters:
    ///   - toast: The toast to show, set back to `nil` once it hides.
    ///   - bottomInset: Extra space below it, e.g. for a floating button.
    func profileToast(_ toast: Binding<ProfileToast?>, bottomInset: CGFloat = 0) -> some View {
        modifier(ProfileToastModifier(toast: toast, bottomInset: bottomInset))
    }
}
