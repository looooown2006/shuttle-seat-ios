import SwiftUI

@main
struct ShuttleSeatApp: App {
    @StateObject private var authStore: AppAuthStore
    @StateObject private var webVPNStore: WebVPNStore
    @StateObject private var bookingStore: BookingStore
    @StateObject private var libraryStore: LibraryStore
    @StateObject private var campusEntryStore: CampusEntryStore
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AppIntegrityGuard.applyDebuggerProtection()

        let auth = AppAuthStore()
        let webVPN = WebVPNStore()
        let booking = BookingStore(authProvider: webVPN)
        let library = LibraryStore(authProvider: webVPN)
        let campusEntry = CampusEntryStore(authProvider: webVPN)

        library.onKeepAliveDemandChanged = { [weak booking, weak library, weak auth] in
            Task { @MainActor in
                let unlocked = auth?.isUnlocked ?? false
                booking?.setExternalKeepAliveNeeded(unlocked && (library?.hasPendingScheduledPlan ?? false))
            }
        }
        booking.setExternalKeepAliveNeeded(auth.isUnlocked && library.hasPendingScheduledPlan)
        webVPN.allowBackgroundRefresh = { [weak auth, weak booking] in
            (auth?.isUnlocked ?? false) && (booking?.isBackgroundKeepAliveRunning ?? false)
        }

        _authStore = StateObject(wrappedValue: auth)
        _webVPNStore = StateObject(wrappedValue: webVPN)
        _bookingStore = StateObject(wrappedValue: booking)
        _libraryStore = StateObject(wrappedValue: library)
        _campusEntryStore = StateObject(wrappedValue: campusEntry)
        #if DEBUG
        if auth.isUnlocked {
            LANLogServer.shared.startIfEnabled()
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if authStore.isUnlocked {
                    ContentView()
                        .environmentObject(authStore)
                        .environmentObject(bookingStore)
                        .environmentObject(webVPNStore)
                        .environmentObject(libraryStore)
                        .environmentObject(campusEntryStore)
                } else {
                    AppLockView()
                        .environmentObject(authStore)
                }
            }
            .preferredColorScheme(.dark)
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    Task { @MainActor in
                        await authStore.handleBecomeActive()
                        guard authStore.isUnlocked else { return }
                        bookingStore.handleBecomeActive()
                        webVPNStore.handleBecomeActive()
                        libraryStore.handleBecomeActive()
                        LANLogServer.shared.refreshAddress()
                    }
                }
            }
            .onChange(of: authStore.isUnlocked) { unlocked in
                if !unlocked {
                    bookingStore.setExternalKeepAliveNeeded(false)
                    LANLogServer.shared.stop()
                }
            }
            .onOpenURL { url in
                Task { @MainActor in
                    guard authStore.isUnlocked else { return }
                    _ = await campusEntryStore.handleDeepLink(url)
                }
            }
        }
    }
}
