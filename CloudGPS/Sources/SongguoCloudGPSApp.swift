import SwiftUI

@main
struct SongguoCloudGPSApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onOpenURL { url in
                    if url.scheme?.lowercased() == "songguo" {
                        HotspotShortcut.handleCallback(url)
                    }
                }
        }
    }
}