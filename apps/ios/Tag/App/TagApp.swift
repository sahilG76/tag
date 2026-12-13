import SwiftUI

@main
struct TagApp: App {
    @State private var api = APIStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(api)
        }
    }
}
