import SwiftUI

@main
struct AICodeApp: App {
    @StateObject private var store = ChatStore()
    var body: some Scene {
        WindowGroup {
            NavigationView { ChatView() }
                .navigationViewStyle(.stack)
                .environmentObject(store)
        }
    }
}
