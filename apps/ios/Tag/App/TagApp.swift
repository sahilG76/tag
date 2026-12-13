import SwiftUI

@main
struct TagApp: App {
    @State private var api = APIStore()

    init() {
        Monitoring.start()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(api)
        }
    }
}
