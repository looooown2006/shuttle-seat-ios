import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: BookingStore
    @EnvironmentObject private var webVPNStore: WebVPNStore
    @EnvironmentObject private var libraryStore: LibraryStore
    @EnvironmentObject private var campusEntryStore: CampusEntryStore

    @State private var selectedTab: AppTab = .workbench
    @State private var loginSlot: AccountSlot?
    @State private var paymentSheetItem: PaymentSheetPayload?
    @State private var showWebVPNLogin = false
    @State private var showVisitorLogin = false
    @State private var showCampusEntry = false

    private var pendingBadgeCount: Int {
        let activeShuttlePlans = store.activePlanCount
        let unpaidOrders = store.tasks.reduce(0) { $0 + $1.activePayableOrderCount() }
        let activeLibraryPlans = libraryStore.activePlanCount
        return activeShuttlePlans + unpaidOrders + activeLibraryPlans
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            WorkbenchView(
                selectedTab: $selectedTab,
                showWebVPNLogin: $showWebVPNLogin,
                showVisitorLogin: $showVisitorLogin,
                showCampusEntry: $showCampusEntry
            )
            .tabItem {
                Label("工作台", systemImage: "square.grid.2x2.fill")
            }
            .tag(AppTab.workbench)

            BookingView(
                selectedTab: $selectedTab,
                loginSlot: $loginSlot
            )
            .tabItem {
                Label("班车", systemImage: "bus.fill")
            }
            .tag(AppTab.booking)

            LibraryView(showWebVPNLogin: $showWebVPNLogin)
                .tabItem {
                    Label("图书馆", systemImage: "books.vertical.fill")
                }
                .tag(AppTab.library)

            PlansAndOrdersView(paymentSheetItem: $paymentSheetItem)
                .tabItem {
                    Label("计划与订单", systemImage: "list.bullet.rectangle")
                }
                .badge(pendingBadgeCount)
                .tag(AppTab.plansAndOrders)

            SettingsView(
                loginSlot: $loginSlot,
                showWebVPNLogin: $showWebVPNLogin,
                showVisitorLogin: $showVisitorLogin
            )
            .tabItem {
                Label("设置", systemImage: "gearshape.fill")
            }
            .tag(AppTab.settings)
        }
        .tint(AppTheme.accent)
        .sheet(item: $loginSlot) { slot in
            WebLoginSheet(
                slot: slot,
                webVPNCookie: webVPNStore.webVPNSession?.cookieHeader
            ) { session in
                Task { @MainActor in
                    do {
                        _ = try await store.saveLogin(slot: slot, session: session)
                    } catch {
                        store.setNotice(error.localizedDescription, error: true)
                    }
                }
            }
        }
        .sheet(item: $paymentSheetItem) { item in
            PaymentWebSheet(order: item.order, handoff: item.handoff)
        }
        .sheet(isPresented: $showWebVPNLogin) {
            WebVPNLoginSheet()
        }
        .sheet(isPresented: $showVisitorLogin) {
            VisitorLoginSheet(client: campusEntryStore.client)
        }
        .sheet(isPresented: $showCampusEntry) {
            CampusEntryModalContainer(client: campusEntryStore.client)
        }
    }
}

private struct CampusEntryModalContainer: View {
    let client: CampusEntryClient
    @State private var showVisitorLogin = false
    @State private var showWebVPNLogin = false

    var body: some View {
        CampusEntryView(
            showVisitorLogin: $showVisitorLogin,
            showWebVPNLogin: $showWebVPNLogin
        )
        .sheet(isPresented: $showVisitorLogin) {
            VisitorLoginSheet(client: client)
        }
        .sheet(isPresented: $showWebVPNLogin) {
            WebVPNLoginSheet()
        }
    }
}
