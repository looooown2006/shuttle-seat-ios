import SwiftUI

@main
struct ShuttleSeatApp: App {
    @StateObject private var store = BookingStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
        }
    }
}
