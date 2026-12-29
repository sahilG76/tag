import DesignTokens
import SwiftUI

/// Friend profile: who they are and their friends-visible boards, read-only, with Unfriend in the overflow menu.
struct FriendProfileView: View {
    @Environment(TagStore.self) private var tags
    @Environment(\.dismiss) private var dismiss
    @State private var model: FriendProfileModel
    @State private var confirmingUnfriend = false
    @AppStorage("layout.friendBoards") private var layout: GridLayout = .default
    @Environment(\.dynamicTypeSize) private var textSize
    /// Whether the layout switch has scrolled off the page and floats in the navigation bar.
    @State private var switchFloats = false

    /// Told when the profile can no longer be seen, including after Unfriend.
    private let becameUnavailable: () -> Void

    /// - Parameters:
    ///   - friend: The friend as the last screen showed them.
    ///   - backend: The friends API.
    ///   - becameUnavailable: Told when the profile can no longer be seen, including after Unfriend.
    init(friend: Friend, backend: any FriendsBackend, becameUnavailable: @escaping () -> Void) {
        _model = State(initialValue: FriendProfileModel(friend: friend, backend: backend))
        self.becameUnavailable = becameUnavailable
    }

    var body: some View {
        Group {
            if model.phase == .notAvailable {
                NotAvailableMessage(title: "This profile isn't available")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
                    .edgeToEdgePage()
            }
        }
        .background(Theme.colors.ground.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.phase != .notAvailable {
                if switchFloats {
                    ToolbarItem(placement: .topBarTrailing) { LayoutPicker(selection: $layout) }
                        .sharedBackgroundVisibility(.hidden)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Unfriend", systemImage: "person.badge.minus", role: .destructive) { confirmingUnfriend = true }
                    }
                }
            }
        }
        .task { await model.load() }
        .onReturnFromBackground { Task { await model.load() } }
        .onChange(of: model.phase) { _, phase in
            if phase == .notAvailable {
                confirmingUnfriend = false
                becameUnavailable()
            }
        }
        .sheet(isPresented: $confirmingUnfriend) {
            UnfriendSheet(model: model, firstName: model.friend.firstName) {
                confirmingUnfriend = false
                dismiss()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ProfileAvatar(name: model.friend.name, photoKey: model.friend.photoKey, size: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.friend.name)
                    .font(.custom(Theme.Typography.family, size: 20).weight(.bold))
                    .foregroundStyle(Theme.colors.text)
                Text(model.subtitle)
                    .font(.custom(Theme.Typography.family, size: 13))
                    .foregroundStyle(Theme.colors.muted)
            }
            .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .padding(.horizontal, Theme.Spacing.space2)
        .padding(.bottom, Theme.Spacing.space3)
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading, .notAvailable:
            VStack(spacing: 0) {
                header.padding(.horizontal, Theme.Spacing.space4)
                BoardsPlaceholderGrid(layout: layout, controlsHeight: 62)
            }
        case .failed:
            VStack(spacing: 0) {
                header.padding(.horizontal, Theme.Spacing.space4)
                ProfileMessage(title: "Couldn't load this profile", message: "Check your connection and try again.", actionTitle: "Retry") {
                    Task { await model.load() }
                }
            }
        case .loaded:
            ScrollView {
                header.padding(.horizontal, PhotoGrid.headerInset)
                if model.boards.isEmpty {
                    ProfileMessage(
                        title: "No boards yet",
                        message: "When \(model.friend.firstName) shares a board, it shows up here.",
                        actionTitle: nil, action: nil
                    )
                    .containerRelativeFrame(.vertical) { height, _ in height * 0.7 }
                } else {
                    HStack {
                        Spacer()
                        LayoutPicker(selection: $layout)
                            .handsOver(to: $switchFloats)
                    }
                    .padding(.horizontal, PhotoGrid.headerInset)
                    .padding(.bottom, Theme.Spacing.space3)
                    boards
                }
            }
            .tagRefreshable { await Task { await model.load() }.value }
        }
    }

    private var boards: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: PhotoGrid.gap, alignment: .top), count: layout.columns),
            spacing: layout.rowSpacing
        ) {
            ForEach(model.boards) { board in
                NavigationLink(value: FriendsRoute.board(FriendBoardName(id: board.id, name: board.name), owner: model.friend)) {
                    BoardCardView(board: board, layout: layout)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the board")
            }
        }
        .padding(.bottom, 96)
    }
}

/// The confirm for Unfriend (Q7). It stays up while the call runs, and shows a failure in the app's toast.
struct UnfriendSheet: View {
    let model: FriendProfileModel
    /// Kept from when the sheet opened, since the profile forgets who it was of once they're unfriended.
    @State var firstName: String
    /// Told once they're no longer friends.
    let unfriended: () -> Void

    @Environment(TagStore.self) private var tags
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Theme.Spacing.space3) {
            Text("Unfriend \(firstName)?")
                .font(Theme.Typography.heading.font)
                .foregroundStyle(Theme.colors.text)
                .accessibilityAddTraits(.isHeader)
            Text("You and \(firstName) won't be able to see each other's boards or new Tags anymore.")
                .font(Theme.Typography.body.font)
                .foregroundStyle(Theme.colors.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task {
                    if await model.unfriend() { unfriended() } else { dismiss() }
                }
            } label: {
                ZStack {
                    Text("Unfriend").opacity(model.isUnfriending ? 0 : 1)
                    if model.isUnfriending { ProgressView().tint(Theme.colors.onRed) }
                }
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.onRed)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Theme.colors.red, in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.top, Theme.Spacing.space2)
            Button("Cancel") { dismiss() }
                .font(.custom(Theme.Typography.family, size: 16).weight(.bold))
                .foregroundStyle(Theme.colors.text)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .disabled(model.isUnfriending)
        .padding(Theme.Spacing.space6)
        .presentationDetents([.height(300)])
        .presentationBackground(Theme.colors.surface)
        .interactiveDismissDisabled(model.isUnfriending)
        .postingToasts(model.toast, to: tags)
        .preferredColorScheme(.dark)
    }
}

/// The calm state of something the viewer can no longer see. It never says why.
struct NotAvailableMessage: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Theme.Typography.heading.font)
            .foregroundStyle(Theme.colors.muted)
            .multilineTextAlignment(.center)
            .padding(Theme.Spacing.space6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
