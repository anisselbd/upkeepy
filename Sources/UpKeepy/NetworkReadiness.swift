import Foundation
import Network

/// Attente du réseau avant le premier contrôle.
///
/// À l'ouverture de session, le Wi-Fi met quelques secondes à se connecter. Un
/// contrôle lancé trop tôt échouerait, et le suivant peut être 24 h plus tard.
enum NetworkReadiness {

    /// Rend la main dès que le réseau répond, ou à la fin du délai.
    static func wait(upTo limit: Duration) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await path in NWPathMonitor() where path.status == .satisfied { return }
            }
            group.addTask { try? await Task.sleep(for: limit) }
            await group.next()
            group.cancelAll()
        }
    }
}
