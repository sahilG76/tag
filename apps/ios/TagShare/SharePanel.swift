import SwiftUI

/// A plain panel with the shared link's store address and whether the person is signed in to Tag.
struct SharePanel: View {
    let isSignedIn: Bool
    let loadLink: () async -> SharedLink?
    let close: () -> Void

    @State private var link: SharedLink?
    @State private var hasLoaded = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if hasLoaded {
                    Text(link?.storeAddress ?? "No web link")
                        .font(.title2.weight(.semibold))
                        .multilineTextAlignment(.center)
                } else {
                    ProgressView()
                }
                Text(isSignedIn ? "Signed in" : "Signed out")
                    .foregroundStyle(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: close)
                }
            }
        }
        .task {
            link = await loadLink()
            hasLoaded = true
        }
    }
}
