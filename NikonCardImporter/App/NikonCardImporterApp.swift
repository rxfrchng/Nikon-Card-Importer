import SwiftUI

@main
struct NikonCardImporterApp: App {
    var body: some Scene {
        WindowGroup {
            MainWindowView()
        }
        .windowResizability(.contentMinSize)
    }
}

