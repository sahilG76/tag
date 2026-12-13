#if DEBUG
import DesignTokens
import SwiftUI

/// Debug-only sheet that points the app at production or a PR environment's API.
struct DevEnvironmentView: View {
    @Environment(APIStore.self) private var api
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""

    private var parsed: URL? { APIEnvironment.parseOrigin(input) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Current") {
                    Text(api.environment.baseURL.absoluteString)
                        .textSelection(.enabled)
                }
                Section {
                    TextField("api-tag-pr-12.up.railway.app", text: $input)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("Use this PR environment") {
                        guard let parsed else { return }
                        api.switchTo(.custom(parsed))
                        dismiss()
                    }
                    .disabled(parsed == nil)
                } header: {
                    Text("PR environment")
                } footer: {
                    Text("The api service's URL from the PR's Railway deployment.")
                }
                Section {
                    Button("Use production") {
                        api.switchTo(.production)
                        dismiss()
                    }
                    .disabled(api.environment == .production)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.colors.surface)
            .navigationTitle("API environment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            if case .custom(let url) = api.environment { input = url.absoluteString }
        }
    }
}
#endif
