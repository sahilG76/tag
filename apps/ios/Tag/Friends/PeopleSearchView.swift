import DesignTokens
import SwiftUI

/// Add friends, from the Friends tab: username search. Contacts and the invite link join it once invites exist.
struct FindFriendsView: View {
    private let requests: FriendRequestsModel
    @State private var search: PeopleSearchModel

    /// - Parameters:
    ///   - backend: The username search API.
    ///   - requests: The viewer's requests.
    init(backend: any FriendRequestsBackend, requests: FriendRequestsModel) {
        self.requests = requests
        _search = State(initialValue: PeopleSearchModel(backend: backend, requests: requests))
    }

    var body: some View {
        ZStack {
            Theme.colors.ground.ignoresSafeArea()
            PeopleSearchView(search: search, requests: requests, startsTyping: true)
        }
        .navigationTitle("Add friends")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The username field and the people it finds, each with their button. Shared by Add friends in onboarding and in the tab.
struct PeopleSearchView: View {
    @Bindable var search: PeopleSearchModel
    let requests: FriendRequestsModel
    /// Whether the keyboard comes up with the screen.
    var startsTyping = false

    @FocusState private var typing: Bool

    var body: some View {
        VStack(spacing: 0) {
            field
                .padding(.horizontal, Theme.Spacing.space6)
                .padding(.top, 20)
            results
        }
        .onAppear { if startsTyping, search.phase == .start { typing = true } }
        .task(id: search.text) {
            guard !(search.text.isEmpty && search.phase == .start) else { return }
            await search.textChanged()
        }
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.colors.muted)
                .accessibilityHidden(true)
            TextField(
                "Search by username", text: $search.text,
                prompt: Text("Search by username").foregroundStyle(Theme.colors.muted)
            )
            .font(.custom(Theme.Typography.family, size: 15))
            .foregroundStyle(Theme.colors.text)
            .tint(Theme.colors.lavender)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .focused($typing)
            .onSubmit { Task { await search.search() } }
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(Theme.colors.surface, in: .rect(cornerRadius: Theme.Radius.md))
        .overlay { RoundedRectangle(cornerRadius: Theme.Radius.md).strokeBorder(Theme.colors.lineStrong) }
        .contentShape(.rect)
        .onTapGesture { typing = true }
    }

    @ViewBuilder private var results: some View {
        switch search.phase {
        case .start:
            note("Find friends by their Tag username.")
        case .searching:
            ProgressView()
                .tint(Theme.colors.muted)
                .padding(.top, Theme.Spacing.space8)
                .frame(maxHeight: .infinity, alignment: .top)
        case .failed:
            VStack(spacing: Theme.Spacing.space2) {
                note("Couldn't search")
                Button("Retry") { Task { await search.search() } }
                    .buttonStyle(.bordered)
                    .tint(Theme.colors.lavender)
                Spacer()
            }
        case .rateLimited:
            note("Too many searches. Try again in a minute.")
        case .loaded where search.people.isEmpty:
            VStack(spacing: 0) {
                Text("No one found for “\(search.searched)”")
                    .font(Theme.Typography.heading.font)
                    .foregroundStyle(Theme.colors.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.top, Theme.Spacing.space8)
                    .padding(.horizontal, Theme.Spacing.space6)
                note("Check the spelling of their username.", top: Theme.Spacing.space2)
            }
        case .loaded:
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.space1) {
                    ForEach(search.people) { person in
                        PersonRow(user: person.user) {
                            ConnectionButton(person: person, isBusy: requests.isBusy(person)) {
                                Task {
                                    if await !requests.act(on: person) { await search.search() }
                                }
                            }
                        }
                    }
                }
                .padding(.top, Theme.Spacing.space3)
                .padding(.bottom, 96)
            }
            .contentMargins(.horizontal, Theme.Spacing.space6, for: .scrollContent)
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private func note(_ text: String, top: CGFloat = Theme.Spacing.space8) -> some View {
        Text(text)
            .font(.custom(Theme.Typography.family, size: 14))
            .foregroundStyle(Theme.colors.muted)
            .multilineTextAlignment(.center)
            .padding(.top, top)
            .padding(.horizontal, Theme.Spacing.space6)
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// Someone's photo, name and username, with their buttons at the end.
struct PersonRow<Actions: View>: View {
    let user: Friend
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: Theme.Spacing.space3) {
            HStack(spacing: Theme.Spacing.space3) {
                ProfileAvatar(name: user.name, photoKey: user.photoKey, size: 40)
                VStack(alignment: .leading, spacing: 0) {
                    Text(user.name)
                        .font(.custom(Theme.Typography.family, size: 15).weight(.bold))
                        .foregroundStyle(Theme.colors.text)
                    Text("@\(user.username)")
                        .font(.custom(Theme.Typography.family, size: 13))
                        .foregroundStyle(Theme.colors.muted)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            actions
        }
        .frame(minHeight: 60)
    }
}

/// Add, Requested, Accept, or "Friends" for someone who already is one.
private struct ConnectionButton: View {
    let person: Person
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        switch person.connection {
        case .none:
            PillButton(title: "Add", isProminent: true, action: action)
                .accessibilityLabel("Add \(person.user.name)")
                .disabled(isBusy)
        case .requested:
            PillButton(title: "Requested", isProminent: false, action: action)
                .accessibilityLabel("Requested, \(person.user.name)")
                .accessibilityHint("Cancels the request")
                .disabled(isBusy)
        case .incoming:
            PillButton(title: "Accept", isProminent: true, action: action)
                .accessibilityLabel("Accept \(person.user.name)")
                .disabled(isBusy)
        case .friend:
            Text("Friends")
                .font(.custom(Theme.Typography.family, size: 13))
                .foregroundStyle(Theme.colors.muted)
                .frame(minWidth: 92)
        }
    }
}

/// The small pill beside a person: filled for the main answer, outlined for the other.
struct PillButton: View {
    let title: String
    let isProminent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.custom(Theme.Typography.family, size: 13).weight(isProminent ? .bold : .medium))
                .foregroundStyle(isProminent ? Theme.colors.ink : Theme.colors.muted)
                .padding(.horizontal, 14)
                .frame(minWidth: 84)
                .frame(height: 36)
                .background(isProminent ? Theme.colors.text : Theme.colors.surface, in: .capsule)
                .overlay { if !isProminent { Capsule().strokeBorder(Theme.colors.lineStrong) } }
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}
