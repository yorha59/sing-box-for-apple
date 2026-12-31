import ApplicationLibrary
import Foundation
import Library
import Perception
import SwiftUI

@main
struct Application: App {
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor private var appDelegate: ApplicationDelegate
    @StateModel private var environments = ExtensionEnvironments()
    @StateModel private var peerStore = TailscaleSSHPeerStore()
    @StateModel private var tailscaleViewModel = TailscaleStatusViewModel()
    @StateModel private var taildropSendManager = TaildropSendManager()
    @StateModel private var taildropInbox = TaildropInboxViewModel()

    init() {
        Task { @MainActor in
            await ImportedFontStore.shared.bootstrap()
        }
    }

    var body: some Scene {
        WindowGroup {
            MainView()
                .tailscaleStatusSubscription(tailscaleViewModel, environments: environments, peerStore: peerStore)
                .environmentModel(environments)
                .environmentModel(peerStore)
                .environmentModel(tailscaleViewModel)
                .environmentModel(taildropSendManager)
                .environmentModel(taildropInbox)
                .onChange(of: scenePhase) { phase in
                    if phase == .active { ControlServer.shared.start(environments: environments) }
                    else if phase == .background { ControlServer.shared.enterBackground() }
                }
                .onAppear { ControlServer.shared.start(environments: environments) }
        }
    }
}
