import SwiftUI

@main
struct TagApp: App {
    @State private var api: APIStore
    @State private var session: SessionModel

    init() {
        Monitoring.start()
        Analytics.start()
        let api = APIStore()
        _api = State(initialValue: api)
        _session = State(initialValue: SessionModel(backend: APISessionBackend(api: api)))
    }

    var body: some Scene {
        WindowGroup {
            AppRouter()
                .environment(api)
                .environment(session)
                .onOpenURL { GoogleSignInProvider.handle($0) }
        }
    }
}
