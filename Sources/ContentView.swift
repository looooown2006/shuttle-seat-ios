import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: BookingStore
    @State private var selectedTab: AppTab = .booking
    @State private var loginSlot: AccountSlot?
    @State private var paymentSheetItem: PaymentSheetPayload?

    private var pendingBadgeCount: Int {
        let activePlans = store.plans.filter { $0.status == .scheduled || $0.status == .running }.count
        let unpaidOrders = store.tasks.flatMap(\.orders).filter { $0.status == .success && $0.hasPayment }.count
        return activePlans + unpaidOrders
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            BookingView(
                selectedTab: $selectedTab,
                loginSlot: $loginSlot
            )
            .tabItem {
                Label("预约", systemImage: "bus.fill")
            }
            .tag(AppTab.booking)

            PlansAndOrdersView(paymentSheetItem: $paymentSheetItem)
                .tabItem {
                    Label("计划与订单", systemImage: "list.bullet.rectangle")
                }
                .badge(pendingBadgeCount)
                .tag(AppTab.plansAndOrders)

            SettingsView(loginSlot: $loginSlot)
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
                .tag(AppTab.settings)
        }
        .tint(AppTheme.accent)
        .sheet(item: $loginSlot) { slot in
            WebLoginSheet(slot: slot) { session in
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
    }
}
