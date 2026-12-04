import SwiftUI

@main
struct AetherMailApp: App {
    @State private var controller = AppController()

    var body: some Scene {
        WindowGroup("AetherMail", id: "main") {
            RootContentView(controller: controller)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1240, height: 780)

        MenuBarExtra("AetherMail", systemImage: "envelope.badge") {
            MenuBarHelperView(controller: controller)
        }
        .menuBarExtraStyle(.window)
    }
}
