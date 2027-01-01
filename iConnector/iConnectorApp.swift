import SwiftUI
import SwiftData

@main
struct iConnectorApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let container: ModelContainer
    @State private var sessionStore = SessionStore()
    @State private var vncStore = VNCSessionStore()
    @State private var browserController = BrowserController()

    init() {
        do {
            let container = try ModelContainer(for: ServerHost.self, SSHKeyItem.self, BrowserBookmark.self, VNCBookmark.self)
            self.container = container
            Self.seedInitialDataIfNeeded(context: container.mainContext)
        } catch {
            fatalError("Failed to initialize ModelContainer: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(sessionStore)
                .environment(vncStore)
                .environment(browserController)
                .preferredColorScheme(.dark)
        }
        .modelContainer(container)
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                sessionStore.handleAppDidEnterBackground()
            case .active:
                sessionStore.handleAppDidBecomeActive()
            default:
                break
            }
        }
    }

    @MainActor
    private static func seedInitialDataIfNeeded(context: ModelContext) {
        let keyCount = (try? context.fetchCount(FetchDescriptor<SSHKeyItem>())) ?? 0
        guard keyCount == 0 else { return }

        let generated = SSHKeyService.generateEd25519Key(comment: "iConnector-iOS")
        let keyItem = SSHKeyItem(
            name: "iConnector-Ed25519",
            keyType: "ED25519",
            publicKeyOpenSSH: generated.publicKeyOpenSSH,
            fingerprint: generated.fingerprint,
            hasPassphrase: false
        )
        try? KeychainService.shared.savePrivateKey(generated.privateKeyOpenSSH, keyID: keyItem.id)
        context.insert(keyItem)
        try? context.save()
    }
}
