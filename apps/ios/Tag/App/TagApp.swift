import SwiftUI

@main
struct TagApp: App {
    @State private var api: APIStore
    @State private var session: SessionModel

    init() {
        Monitoring.start()
        Analytics.start()
        let api = APIStore()
        StoredCookies.removeAPICookies(for: api.environment)
        let session = SessionModel(backend: APISessionBackend(api: api))
        api.onTokenRejected = { [weak session] in session?.tokenRejected($0) }
        _api = State(initialValue: api)
        _session = State(initialValue: session)
    }

    var body: some Scene {
        WindowGroup {
            root
                .environment(api)
                .environment(session)
                .onOpenURL { GoogleSignInProvider.handle($0) }
        }
    }

    @ViewBuilder private var root: some View {
        #if DEBUG
        if let state = EditProfileMockup.State.launched {
            EditProfileMockup(state: state)
        } else {
            AppRouter()
        }
        #else
        AppRouter()
        #endif
    }
}
