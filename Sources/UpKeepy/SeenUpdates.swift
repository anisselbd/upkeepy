import Foundation

/// Mises à jour déjà trouvées, gardées d'un lancement à l'autre.
///
/// Sans cette mémoire, le premier contrôle après un redémarrage servirait de
/// point de départ, et ce qui est sorti pendant que le Mac était éteint ne
/// serait jamais annoncé.
enum SeenUpdates {
    static let key = "seenUpdates"

    /// Retient les mises à jour trouvées et renvoie le nombre de nouvelles.
    ///
    /// Rien n'est oublié quand un paquet disparaît de la liste : un contrôle fait
    /// hors ligne en trouve moins, et tout serait annoncé une seconde fois ensuite.
    static func record(packages: [UpdatePackage], system: [String],
                       in defaults: UserDefaults = .standard) -> Int {
        var found: [String: String] = [:]
        for package in packages {
            let origin = [package.manager.rawValue, package.node?.label, package.name]
            found[origin.compactMap { $0 }.joined(separator: "|")] = package.newVersion
        }
        for update in system {
            found["\(PackageManager.system.rawValue)|\(update)"] = ""
        }

        let saved = defaults.dictionary(forKey: key) as? [String: String]
        defaults.set((saved ?? [:]).merging(found) { _, new in new }, forKey: key)

        // Tout premier contrôle : l'utilisateur vient d'installer l'app et la
        // regarde, rien n'est « nouveau » pour lui.
        guard let saved else { return 0 }
        return found.filter { saved[$0.key] != $0.value }.count
    }
}
