import SwiftUI

@main
struct LunaBridgeApp: App {
    @State private var store = CameraStore()

    var body: some Scene {
        Window("LunaBridge", id: "stage") {
            StageWindowView(store: store)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 600)

        MenuBarExtra {
            MenuBarPopoverView(store: store)
                .preferredColorScheme(.dark)
        } label: {
            Image(systemName: store.isConnected ? "video.fill" : (store.isNearby ? "video.badge.waveform" : "video"))
        }
        .menuBarExtraStyle(.window)
    }
}
