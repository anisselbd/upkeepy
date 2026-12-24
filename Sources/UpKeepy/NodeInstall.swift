import Foundation

/// Une installation de Node et ses paquets globaux.
///
/// Un même Mac en a souvent plusieurs (Homebrew, nvm, Volta…), chacune avec ses
/// propres paquets. UpKeepy les vérifie toutes, et chaque paquet retient la
/// sienne : la mise à jour passe par le npm qui l'a installé.
struct NodeInstall: Hashable, Sendable {
    let npm: String         // chemin absolu
    let prefix: String      // dossier d'installation des paquets globaux
    let volta: String?      // renseigné quand ce npm est celui de Volta

    /// D'où viennent ces paquets, en deux mots, pour les départager à l'écran.
    var label: String {
        if volta != nil { return "Volta" }
        if isHomebrew { return "Homebrew" }
        for (folder, name) in [("/.nvm/", "nvm"), ("/nvm/versions/", "nvm"), ("/fnm/", "fnm"), ("/.fnm/", "fnm"),
                               ("/.asdf/", "asdf"), ("/mise/installs/", "mise"), ("/.nodenv/", "nodenv")]
        where prefix.contains(folder) { return name }
        return (prefix as NSString).abbreviatingWithTildeInPath
    }

    var isHomebrew: Bool {
        (npm as NSString).deletingLastPathComponent == (MaintenanceEngine.brewPath as NSString).deletingLastPathComponent
    }

    /// Lance npm avec **son** Node. `npm` commence par `#!/usr/bin/env node` :
    /// sans son dossier en tête du PATH, il tournerait avec un autre Node et
    /// regarderait les paquets d'une autre installation.
    func run(_ arguments: String, onOutput: ((String) -> Void)? = nil) async -> ShellResult {
        await Shell.run("\(Shell.quote(npm)) \(arguments)",
                        firstInPath: (npm as NSString).deletingLastPathComponent, onOutput: onOutput)
    }

    func runVolta(_ arguments: String, onOutput: ((String) -> Void)? = nil) async -> ShellResult {
        await Shell.run("\(Shell.quote(volta ?? "volta")) \(arguments)",
                        firstInPath: (npm as NSString).deletingLastPathComponent, onOutput: onOutput)
    }

    // MARK: - Recherche

    /// Toutes les installations utilisables, celle du terminal en premier.
    /// `broken` donne le dossier d'un npm trouvé mais qui ne répond pas.
    static func findAll() async -> (installs: [NodeInstall], broken: String?) {
        // fnm crée un dossier par terminal ouvert : on retient sa vraie cible.
        var seenPaths: Set<String> = []
        let candidates = Shell.all("npm").map { path -> String in
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent().resolvingSymlinksInPath().path
            return "\(folder)/npm"
        }.filter { seenPaths.insert($0).inserted }

        let found = await withTaskGroup(of: (Int, NodeInstall?).self) { group in
            for (index, npm) in candidates.enumerated() {
                group.addTask { (index, await identify(npm)) }
            }
            var results = [NodeInstall?](repeating: nil, count: candidates.count)
            for await (index, install) in group { results[index] = install }
            return results
        }
        // Deux npm peuvent partager les mêmes paquets (`prefix` dans `.npmrc`).
        var seenPrefixes: Set<String> = []
        let installs = found.compactMap { $0 }.filter { seenPrefixes.insert($0.prefix).inserted }
        let broken = installs.isEmpty ? candidates.first.map { ($0 as NSString).deletingLastPathComponent } : nil
        return (installs, broken)
    }

    private static func identify(_ npm: String) async -> NodeInstall? {
        let target = URL(fileURLWithPath: npm).resolvingSymlinksInPath()
        if target.lastPathComponent == "volta-shim" {
            let sibling = target.deletingLastPathComponent().appendingPathComponent("volta").path
            let volta = FileManager.default.isExecutableFile(atPath: sibling) ? sibling : Shell.which("volta")
            guard let volta else { return nil }
            return NodeInstall(npm: npm, prefix: (npm as NSString).deletingLastPathComponent, volta: volta)
        }
        let result = await NodeInstall(npm: npm, prefix: "", volta: nil).run("prefix -g")
        guard result.ok,
              let prefix = result.stdout.split(whereSeparator: \.isNewline).map(String.init).last(where: { $0.hasPrefix("/") })
        else { return nil }
        return NodeInstall(npm: npm, prefix: prefix, volta: nil)
    }

    /// Paquets que l'utilisateur a installés, d'après le dossier. Sert à ne pas
    /// parler d'une installation où il n'a rien mis.
    var hasOwnPackages: Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "\(prefix)/lib/node_modules")) ?? []
        return names.contains { !$0.hasPrefix(".") && !Self.bundled.contains($0) }
    }

    var isWritable: Bool { FileManager.default.isWritableFile(atPath: "\(prefix)/lib/node_modules") }

    /// Livrés avec Node. Leur version suit la sienne : passer `npm` à la dernière
    /// version sur un Node plus ancien peut le rendre inutilisable. On ne les
    /// propose que chez Homebrew, qui tient Node lui-même à jour.
    static let bundled: Set<String> = ["npm", "corepack"]
}
