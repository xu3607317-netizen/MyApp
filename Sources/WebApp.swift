import SwiftUI

@main
struct AICodeWebApp: App {
    var body: some Scene {
        WindowGroup {
            WebShell()
                .ignoresSafeArea(.keyboard)
        }
    }
}
