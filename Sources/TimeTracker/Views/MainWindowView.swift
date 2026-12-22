import SwiftUI

struct MainWindowView: View {
    @EnvironmentObject var store: DataStore
    @EnvironmentObject var navigation: AppNavigation

    var body: some View {
        TabView(selection: $navigation.selectedTab) {
            ClientsProjectsView()
                .tabItem {
                    Label("Clients & Projects", systemImage: "person.2.fill")
                }
                .tag(MainTab.clients)

            LogView()
                .tabItem {
                    Label("Time Log & Export", systemImage: "clock.arrow.circlepath")
                }
                .tag(MainTab.log)

            StorageView()
                .tabItem {
                    Label("Storage", systemImage: "externaldrive.badge.icloud")
                }
                .tag(MainTab.storage)

            MCPView()
                .tabItem {
                    Label("MCP", systemImage: "sparkles")
                }
                .tag(MainTab.mcp)
        }
        .frame(minWidth: 780, minHeight: 540)
    }
}
