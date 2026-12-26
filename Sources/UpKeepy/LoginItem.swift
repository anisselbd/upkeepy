import Foundation
import ServiceManagement

/// Ouverture d'UpKeepy à chaque ouverture de session.
///
/// macOS garde lui-même ce réglage, et l'utilisateur peut le changer dans les
/// Réglages Système. On n'en garde donc aucune copie : l'état est toujours relu.
enum LoginItem {

    enum Problem: Error, Equatable {
        /// App ouverte depuis le DMG ou une copie temporaire de macOS.
        case notInstalled
        /// Refusée dans les Réglages Système : seul l'utilisateur peut revenir dessus.
        case needsApproval
        case failed(String)

        var title: String {
            switch self {
            case .notInstalled:  return "Move UpKeepy to Applications first"
            case .needsApproval: return "Allow UpKeepy in System Settings"
            case .failed:        return "Launch at login couldn't be changed"
            }
        }

        var detail: String {
            switch self {
            case .notInstalled:
                return "UpKeepy is running from a temporary location, so macOS couldn't find it at the next login. "
                    + "Quit it, drag it to Applications, then open it from there."
            case .needsApproval:
                return "It was turned off in System Settings → General → Login Items. Turn UpKeepy back on there."
            case .failed(let reason):
                return reason
            }
        }
    }

    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            guard !isTemporary(Bundle.main.bundlePath) else { throw Problem.notInstalled }
            // Une app refusée dans les Réglages fait échouer l'inscription : c'est
            // l'état relu ensuite qui dit pourquoi, pas l'erreur.
            let failure = attempt { try service.register() }
            switch service.status {
            case .enabled:          return
            case .requiresApproval: throw Problem.needsApproval
            default:                throw Problem.failed(failure ?? "macOS didn't give a reason.")
            }
        } else {
            let failure = attempt { try service.unregister() }
            if service.status == .enabled {
                throw Problem.failed(failure ?? "macOS didn't give a reason.")
            }
        }
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Un DMG éjecté ou une copie de quarantaine n'existera plus à la prochaine
    /// ouverture de session.
    static func isTemporary(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/")
    }

    private static func attempt(_ action: () throws -> Void) -> String? {
        do { try action(); return nil } catch { return error.localizedDescription }
    }
}
