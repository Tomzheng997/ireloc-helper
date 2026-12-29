import SwiftUI

@main
struct iRelocHelperApp: App {
    @StateObject private var monitor = LocationMonitor()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(monitor)
        }
    }
}
