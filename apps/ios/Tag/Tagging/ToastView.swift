import DesignTokens
import SwiftUI

/// The tagging toast: an olive dot for success with OK or Undo, a red dot with Retry for a failure. It hides itself after a few
/// seconds, counting only while `isVisible`, so a toast under the save sheet waits.
struct ToastView: View {
    let toast: TagStore.Toast
    let isVisible: Bool
    let dismiss: () -> Void

    @Environment(\.dynamicTypeSize) private var textSize

    private struct TimerKey: Equatable {
        let id: UUID
        let isVisible: Bool
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(toast.kind == .success ? Theme.colors.oliveText : Theme.colors.redText)
                .frame(width: 10, height: 10)
                .accessibilityHidden(true)
            Text(toast.message)
                .font(.custom(Theme.Typography.family, size: 14))
                .foregroundStyle(Theme.colors.text)
                .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(actionTitle) {
                (toast.retry ?? toast.undo)?()
                dismiss()
            }
            .font(.custom(Theme.Typography.family, size: 14).weight(.bold))
            .foregroundStyle(Theme.colors.lavender)
            .frame(minWidth: 44, minHeight: 44)
        }
        .padding(.leading, Theme.Spacing.space4)
        .padding(.trailing, Theme.Spacing.space2)
        .frame(minHeight: 52)
        .background(Theme.colors.inkRaised, in: .rect(cornerRadius: 16))
        .padding(.horizontal, Theme.Spacing.space4)
        .accessibilityElement(children: .contain)
        .task(id: TimerKey(id: toast.id, isVisible: isVisible)) {
            guard isVisible else { return }
            try? await Task.sleep(for: toast.retry == nil && toast.undo == nil ? .seconds(3) : .seconds(6))
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }

    private var actionTitle: String {
        if toast.retry != nil { return "Retry" }
        return toast.undo == nil ? "OK" : "Undo"
    }
}

extension View {
    /// Shows the tagging toast, the save sheet and the "Share with friends?" prompt over this view, from the ``TagStore`` in the environment.
    ///
    /// - Parameters:
    ///   - tags: The app-wide store that holds the toasts and the open save sheet.
    ///   - toastFloor: The height toasts sit above, measured by ``measuresToastFloor()``.
    func tagging(_ tags: TagStore, toastFloor: CGFloat) -> some View {
        modifier(TaggingPresenter(tags: tags, toastFloor: toastFloor))
    }

    /// Reports how much of the screen's bottom is taken by the tab bar, this view's floating button or the home indicator,
    /// so toasts sit just above it. Apply it before the `safeAreaInset` that adds the button.
    func measuresToastFloor() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: ToastFloorKey.self, value: proxy.safeAreaInsets.bottom)
            }
        }
    }

    /// Reads the tallest floor measured by ``measuresToastFloor()`` in this view.
    ///
    /// - Parameter action: Told the floor's height from the bottom of the screen, each time it changes.
    func onToastFloorChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        onPreferenceChange(ToastFloorKey.self, perform: action)
    }

    /// Shows the app's toasts at the bottom of this view, such as inside a sheet that would otherwise hide them.
    ///
    /// - Parameters:
    ///   - tags: The app-wide store that holds the toasts.
    ///   - isVisible: Whether the toast counts down to hiding; a toast under the save sheet waits.
    ///   - floor: The height from the bottom of the screen that toasts sit above, or `nil` for the bottom safe area.
    func tagToasts(_ tags: TagStore, isVisible: Bool = true, floor: CGFloat? = nil) -> some View {
        overlay(alignment: .bottom) {
            ZStack {
                if let toast = tags.toast {
                    ToastView(toast: toast, isVisible: isVisible) { tags.dismissToast(toast) }
                        .padding(.bottom, floor.map { $0 + Theme.Spacing.space2 } ?? Theme.Spacing.space4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .onAppear { AccessibilityNotification.Announcement(toast.message).post() }
                        .id(toast.id)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(edges: floor == nil ? [] : .bottom)
        }
        .animation(.snappy, value: tags.toast)
    }

    /// Shows each new toast a screen's model sets in the app's one toast spot.
    ///
    /// - Parameters:
    ///   - toast: The model's latest toast.
    ///   - tags: The app-wide store that shows toasts.
    func postingToasts(_ toast: TagStore.Toast?, to tags: TagStore) -> some View {
        onChange(of: toast) { _, new in
            if let new { tags.post(new) }
        }
    }
}

extension TagStore.Toast {
    /// A success toast with an olive dot, e.g. `Added 3 Tags`.
    static func success(_ message: String) -> TagStore.Toast {
        TagStore.Toast(message: message, kind: .success, retry: nil)
    }

    /// A success toast with Undo in place of OK. A new one replaces the last, so Undo is always for the latest change.
    static func undoable(_ message: String, undo: @escaping () -> Void) -> TagStore.Toast {
        TagStore.Toast(message: message, kind: .success, retry: nil, undo: undo)
    }

    /// A failure toast with a red dot, e.g. `Couldn't save the new order — try again`.
    static func failure(_ message: String) -> TagStore.Toast {
        TagStore.Toast(message: message, kind: .failure, retry: nil)
    }
}

private struct ToastFloorKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct TaggingPresenter: ViewModifier {
    let tags: TagStore
    let toastFloor: CGFloat

    func body(content: Content) -> some View {
        content
            .tagToasts(tags, isVisible: tags.sheet == nil, floor: toastFloor)
            .sheet(item: sheet) { request in
                SaveSheet(request: request)
                    .environment(tags)
            }
            .alert("Share with friends?", isPresented: shareOffered, presenting: tags.shareOffer) { _ in
                Button("Share with friends") { Task { await tags.shareOfferedBoard() } }
                Button("Not now", role: .cancel) { tags.shareOffer = nil }
            } message: { board in
                Text("Friends will see \(board.name) on your profile. You can make it private again anytime.")
            }
            .postingToasts(tags.boards.toast, to: tags)
    }

    private var shareOffered: Binding<Bool> {
        Binding(
            get: { tags.shareOffer != nil && tags.sheet == nil },
            set: { if !$0 { tags.shareOffer = nil } }
        )
    }

    private var sheet: Binding<TagStore.SheetRequest?> {
        Binding(
            get: { tags.sheet },
            set: { if $0 == nil { tags.cancelSheet() } }
        )
    }
}
