import SwiftUI

enum RootTab: Hashable {
    case hosts
    case browser
    case vnc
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

            VNCListView()
                .tabItem {
                    Label("VNC", systemImage: "display")
                }
                .tag(RootTab.vnc)
        }
        .tint(AppTheme.accentGreen)
    }
}
