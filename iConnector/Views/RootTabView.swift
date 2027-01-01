import SwiftUI

enum RootTab: Hashable {
    case hosts
    case browser
}

struct RootTabView: View {
    @Environment(BrowserController.self) private var browser

    var body: some View {
        @Bindable var bindableBrowser = browser

        TabView(selection: $bindableBrowser.selectedMainTab) {
            HostListView()
                .tabItem {
                    Label("主机", systemImage: "terminal.fill")
                }
                .tag(RootTab.hosts)

            TailscaleBrowserView()
                .tabItem {
                    Label("浏览器", systemImage: "safari.fill")
                }
                .tag(RootTab.browser)
        }
        .tint(AppTheme.accentGreen)
    }
}
