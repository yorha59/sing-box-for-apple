import ApplicationLibrary
import Foundation
import Library
import SwiftUI

@main
struct Application: App {
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor private var appDelegate: ApplicationDelegate
    @StateObject private var environments = ExtensionEnvironments()
    @StateObject private var peerStore = TailscaleSSHPeerStore()
    @StateObject private var tailscaleViewModel = TailscaleStatusViewModel()
    @StateObject private var taildropSendManager = TaildropSendManager()
    @StateObject private var taildropInbox = TaildropInboxViewModel()

    init() {
        Task { @MainActor in
            await ImportedFontStore.shared.bootstrap()
        }
    }

    var body: some Scene {
        WindowGroup {
            MainView()
                .tailscaleStatusSubscription(tailscaleViewModel, environments: environments, peerStore: peerStore)
                .environmentObject(environments)
                .environmentObject(peerStore)
                .environmentObject(tailscaleViewModel)
                .environmentObject(taildropSendManager)
                .environmentObject(taildropInbox)
                .onChange(of: scenePhase) { phase in
                    if phase == .active { ControlServer.shared.start(environments: environments) }
                    else if phase == .background { ControlServer.shared.enterBackground() }
                }
                .onAppear { ControlServer.shared.start(environments: environments) }
        }
    }
}
