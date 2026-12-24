import SwiftUI

@main
enum EntryPoint {
    static func main() {
        // Lancé par `UserEnvironment` depuis le shell de l'utilisateur : répondre
        // et s'arrêter, sans démarrer l'interface.
        if CommandLine.arguments.contains(UserEnvironment.printFlag) {
            UserEnvironment.printForParent()
            return
        }
        UpKeepyApp.main()
    }
}

struct UpKeepyApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environmentObject(state)
        } label: {
            Image(systemName: state.status.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)
    }
}
