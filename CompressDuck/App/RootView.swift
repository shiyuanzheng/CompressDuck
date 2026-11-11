import SwiftUI

enum AppTab: Hashable {
    case home
    case history
    case settings
}

struct RootView: View {
    @State private var tab: AppTab = .home

    var body: some View {
        TabView(selection: $tab) {
            HomeView(onShowAllHistory: { tab = .history })
                .tabItem { Label("首页", systemImage: "house.fill") }
                .tag(AppTab.home)

            HistoryView()
                .tabItem { Label("历史", systemImage: "clock.arrow.circlepath") }
                .tag(AppTab.history)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(AppTab.settings)
        }
        .fontDesign(.rounded)
        .tint(Duck.yellowDeep)
    }
}
