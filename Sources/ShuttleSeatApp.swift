import SwiftUI

@main
struct ShuttleSeatApp: App {
    @StateObject private var webVPNStore: WebVPNStore
    @StateObject private var bookingStore: BookingStore
    @StateObject private var libraryStore: LibraryStore
    @StateObject private var campusEntryStore: CampusEntryStore
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let webVPN = WebVPNStore()
        let booking = BookingStore(authProvider: webVPN)
        let library = LibraryStore(authProvider: webVPN)
        let campusEntry = CampusEntryStore(authProvider: webVPN)

        library.onKeepAliveDemandChanged = { [weak booking, weak library] in
            Task { @MainActor in
                booking?.setExternalKeepAliveNeeded(library?.hasPendingScheduledPlan ?? false)
            }
        }
        booking.setExternalKeepAliveNeeded(library.hasPendingScheduledPlan)

        _webVPNStore = StateObject(wrappedValue: webVPN)
        _bookingStore = StateObject(wrappedValue: booking)
        _libraryStore = StateObject(wrappedValue: library)
        _campusEntryStore = StateObject(wrappedValue: campusEntry)
        LANLogServer.shared.startIfEnabled()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(bookingStore)
                .environmentObject(webVPNStore)
                .environmentObject(libraryStore)
                .environmentObject(campusEntryStore)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        bookingStore.handleBecomeActive()
                        webVPNStore.handleBecomeActive()
                        libraryStore.handleBecomeActive()
                        LANLogServer.shared.refreshAddress()
                    }
                }
                .onOpenURL { url in
                    Task { @MainActor in
                        _ = await campusEntryStore.handleDeepLink(url)
                    }
                }
        }
    }
}
