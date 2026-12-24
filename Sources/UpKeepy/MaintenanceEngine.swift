import Foundation
import AppKit

/// Cœur métier : interroge chaque gestionnaire de paquets, détecte les casks
/// fantômes et applique les mises à jour. Tout est `nonisolated` afin de
/// pouvoir être appelé en parallèle depuis l'`AppState` (MainActor).
enum MaintenanceEngine {

    /// Chemin absolu de `brew` selon l'architecture.
    static let brewPath: String = {
        for path in ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "brew"
    }()

    static var isHomebrewInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: brewPath)
    }

    // MARK: - Vérifications

    /// Met à jour l'index Homebrew puis liste les paquets périmés (formules + apps).
    /// Renvoie aussi les casks fantômes, en les retirant de la liste des MAJ
    /// (ils ne peuvent pas être mis à jour normalement).
    static func checkHomebrew() async -> (packages: [UpdatePackage], ghosts: [GhostCask]) {
        guard isHomebrewInstalled else { return ([], []) }

        _ = await Shell.run("\(brewPath) update")

        async let formulaTask = Shell.run("\(brewPath) outdated --formula --verbose")
        async let caskTask = Shell.run("\(brewPath) outdated --cask --verbose --greedy")
        let (formula, cask) = await (formulaTask, caskTask)

        var packages = parseBrewOutdated(formula.stdout, manager: .homebrew)
        packages += parseBrewOutdated(cask.stdout, manager: .homebrewCask)

        let ghosts = await detectGhostCasks()
        let ghostTokens = Set(ghosts.map(\.token))
        packages.removeAll { $0.manager == .homebrewCask && ghostTokens.contains($0.name) }

        return (packages, ghosts)
    }

    /// Détecte les casks dont l'application n'existe plus sur le disque.
    static func detectGhostCasks() async -> [GhostCask] {
        guard isHomebrewInstalled else { return [] }

        let list = await Shell.run("\(brewPath) list --cask")
        guard list.ok else { return [] }
        let casks = list.stdout
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !casks.isEmpty else { return [] }

        let info = await Shell.run("\(brewPath) info --cask --json=v2 \(casks.joined(separator: " "))")
        guard info.ok, let data = info.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let caskArray = root["casks"] as? [[String: Any]] else { return [] }

        let fm = FileManager.default
        let home = NSHomeDirectory()
        var ghosts: [GhostCask] = []

        for cask in caskArray {
            guard let token = cask["token"] as? String else { continue }
            let version = (cask["installed"] as? String)
                ?? (cask["version"] as? String) ?? "?"

            // Récupère les noms d'apps déclarés dans les artefacts du cask.
            var appNames: [String] = []
            if let artifacts = cask["artifacts"] as? [Any] {
                for artifact in artifacts {
                    if let dict = artifact as? [String: Any],
                       let apps = dict["app"] as? [Any] {
                        for app in apps where app is String {
                            appNames.append(app as! String)
                        }
                    }
                }
            }
            // Pas une app (ex. font, pilote…) : hors périmètre de détection.
            guard !appNames.isEmpty else { continue }

            let anyExists = appNames.contains { name in
                fm.fileExists(atPath: "/Applications/\(name)")
                    || fm.fileExists(atPath: "\(home)/Applications/\(name)")
            }
            if !anyExists {
                ghosts.append(GhostCask(token: token, version: version, appName: appNames.first ?? token))
            }
        }
        return ghosts
    }

    /// Paquets npm globaux périmés, dans toutes les installations de Node.
    static func checkNpm() async -> (packages: [UpdatePackage], notes: [CheckNote]) {
        let (installs, broken) = await NodeInstall.findAll()
        guard !installs.isEmpty else {
            if let broken {
                let folder = (broken as NSString).abbreviatingWithTildeInPath
                return ([], [CheckNote(text: "npm was found in \(folder) but isn't working, so its packages weren't checked.",
                                       isProblem: true)])
            }
            return ([], [CheckNote(text: "npm wasn't found, so its packages aren't checked.", isProblem: false)])
        }

        var packages: [UpdatePackage] = []
        var notes: [CheckNote] = []
        await withTaskGroup(of: (Int, [UpdatePackage], CheckNote?).self) { group in
            for (index, install) in installs.enumerated() {
                // Installation secondaire protégée : la mise à jour échouerait à
                // chaque fois. On le dit, sauf si l'utilisateur n'y a rien mis.
                if index > 0, install.volta == nil, !install.isWritable {
                    if install.hasOwnPackages {
                        notes.append(CheckNote(text: "npm in \(install.label) needs admin rights, so its packages aren't checked.",
                                               isProblem: false))
                    }
                    continue
                }
                group.addTask {
                    let (found, note) = install.volta == nil
                        ? await outdatedNpm(install) : await outdatedVolta(install)
                    return (index, found, note)
                }
            }
            var results = [[UpdatePackage]](repeating: [], count: installs.count)
            for await (index, found, note) in group {
                results[index] = found
                if let note, !notes.contains(note) { notes.append(note) }
            }
            packages = results.flatMap { $0 }
        }
        return (packages, notes)
    }

    /// `npm outdated -g --json` pour une installation.
    private static func outdatedNpm(_ install: NodeInstall) async -> ([UpdatePackage], CheckNote?) {
        let result = await install.run("outdated -g --json")
        return parseNpmOutdated(result.stdout, install: install)
    }

    /// Sépare « rien à mettre à jour » (`{}`) d'un échec, que npm renvoie aussi
    /// en JSON : `{"error": {"code": "ENOTFOUND", "summary": …}}`.
    static func parseNpmOutdated(_ output: String, install: NodeInstall) -> ([UpdatePackage], CheckNote?) {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return ([], nil) }   // anciennes versions de npm : rien à signaler
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return ([], npmFailure(code: nil))
        }
        if let error = object["error"] as? [String: Any], error["current"] == nil, error["latest"] == nil {
            return ([], npmFailure(code: error["code"] as? String))
        }

        var packages: [UpdatePackage] = []
        for (name, value) in object {
            // Un paquet présent plusieurs fois arrive sous forme de liste.
            guard let info = (value as? [String: Any]) ?? (value as? [[String: Any]])?.first else { continue }
            if NodeInstall.bundled.contains(name), !install.isHomebrew { continue }
            let current = info["current"] as? String ?? "?"
            let latest = info["latest"] as? String ?? "?"
            guard current != latest else { continue }
            packages.append(UpdatePackage(name: name, manager: .npm, currentVersion: current,
                                          newVersion: latest, node: install))
        }
        return (packages.sorted { $0.name < $1.name }, nil)
    }

    private static func npmFailure(code: String?) -> CheckNote {
        let network = ["ENOTFOUND", "ECONNREFUSED", "ECONNRESET", "ETIMEDOUT", "EAI_AGAIN", "ENETUNREACH", "ERR_SOCKET_TIMEOUT"]
        if let code, network.contains(code) {
            return CheckNote(text: "npm packages weren't checked: the npm registry can't be reached.", isProblem: true)
        }
        return CheckNote(text: "npm packages weren't checked: npm returned an error\(code.map { " (\($0))" } ?? "").",
                         isProblem: true)
    }

    /// Volta range chaque paquet à part, `npm outdated -g` ne les voit pas : on
    /// lui demande sa liste, puis au registre la dernière version de chacun.
    private static func outdatedVolta(_ install: NodeInstall) async -> ([UpdatePackage], CheckNote?) {
        let list = await install.runVolta("list all --format plain")
        guard list.ok else { return ([], npmFailure(code: nil)) }
        let installed = parseVoltaList(list.stdout)

        return await withTaskGroup(of: (String, String, ShellResult).self) { group in
            for (name, version) in installed {
                group.addTask { (name, version, await install.run("view \(Shell.quote(name)) version --json")) }
            }
            var packages: [UpdatePackage] = []
            var note: CheckNote?
            for await (name, version, result) in group {
                let answer = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8), options: .fragmentsAllowed)
                if let latest = answer as? String {
                    guard latest != version else { continue }
                    packages.append(UpdatePackage(name: name, manager: .npm, currentVersion: version,
                                                  newVersion: latest, node: install))
                } else {
                    let error = (answer as? [String: Any])?["error"] as? [String: Any]
                    note = npmFailure(code: error?["code"] as? String)
                }
            }
            return (packages.sorted { $0.name < $1.name }, note)
        }
    }

    /// Lignes du type `package @vue/cli@5.0.8 / vue / node@22.24.0 npm@built-in (default)`.
    static func parseVoltaList(_ output: String) -> [(name: String, version: String)] {
        output.split(whereSeparator: \.isNewline).compactMap { raw in
            let words = raw.split(separator: " ")
            guard words.count >= 2, words[0] == "package",
                  let at = words[1].lastIndex(of: "@"), at != words[1].startIndex else { return nil }
            return (String(words[1][..<at]), String(words[1][words[1].index(after: at)...]))
        }
    }

    /// Gems périmés (`gem outdated`).
    ///
    /// Le Ruby système d'Apple est ignoré, voir `locateGem()`.
    static func checkGems() async -> (packages: [UpdatePackage], notes: [CheckNote]) {
        guard case .found(let gem) = await locateGem() else { return ([], []) }
        let result = await runGem(gem, "outdated")
        guard result.ok || !result.stdout.isEmpty else {
            return ([], [CheckNote(text: "RubyGems weren't checked: gem returned an error.", isProblem: true)])
        }
        var packages: [UpdatePackage] = []
        for raw in result.stdout.split(separator: "\n") {
            // Format : "name (1.0 < 2.0)"
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let open = line.firstIndex(of: "("),
                  let close = line.firstIndex(of: ")") else { continue }
            let name = line[line.startIndex..<open].trimmingCharacters(in: .whitespaces)
            let inside = String(line[line.index(after: open)..<close])
            let parts = inside.components(separatedBy: "<")
            guard parts.count == 2 else { continue }
            packages.append(UpdatePackage(
                name: name, manager: .gem,
                currentVersion: parts[0].trimmingCharacters(in: .whitespaces),
                newVersion: parts[1].trimmingCharacters(in: .whitespaces)))
        }
        return (packages, [])
    }

    /// Lance `gem` avec son propre Ruby en tête du PATH.
    private static func runGem(_ gem: String, _ arguments: String,
                               onOutput: ((String) -> Void)? = nil) async -> ShellResult {
        await Shell.run("\(Shell.quote(gem)) \(arguments)",
                        firstInPath: (gem as NSString).deletingLastPathComponent, onOutput: onOutput)
    }

    /// Résultat de la recherche d'un `gem` utilisable.
    enum GemLookup: Equatable {
        case found(String)   // chemin absolu, jamais celui d'Apple
        case appleOnly       // seul le Ruby système est présent
        case missing         // aucun `gem` dans le PATH
    }

    /// Point d'entrée unique pour obtenir `gem` : vérification, mise à jour et
    /// désinstallation passent toutes par ici.
    ///
    /// On ignore complètement le **Ruby système Apple** (`/usr/bin/gem`) : ses
    /// gems sont livrés avec macOS, les mettre à jour nécessite `sudo` et
    /// peut casser des composants système (CFPropertyList, bigdecimal, etc.).
    /// La recherche est refaite à chaque appel, car le `gem` de Homebrew peut
    /// disparaître en cours de route si `brew upgrade ruby` échoue à se lier.
    static func locateGem() async -> GemLookup {
        let candidates = Shell.all("gem")
        for gem in candidates where !isAppleGem(gem) {
            if await isUsableGem(gem) { return .found(gem) }
        }
        return candidates.contains(where: isAppleGem) ? .appleOnly : .missing
    }

    /// Les relais de rbenv, asdf et mise portent le nom `gem` mais mènent à la
    /// version choisie, qui peut être le Ruby d'Apple (`rbenv global system`) ou
    /// aucune. Le chemin ne suffit donc pas : on demande à `gem` quel Ruby il lance.
    private static func isUsableGem(_ gem: String) async -> Bool {
        guard gem.contains("/shims/") else { return true }
        let result = await runGem(gem, "environment")
        guard result.ok, let ruby = parseRubyExecutable(result.stdout) else { return false }
        return !isAppleRuby(ruby)
    }

    /// Ligne `  - RUBY EXECUTABLE: /chemin/vers/ruby` de `gem environment`.
    static func parseRubyExecutable(_ output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .first { $0.contains("RUBY EXECUTABLE:") }?
            .components(separatedBy: "RUBY EXECUTABLE:").last?
            .trimmingCharacters(in: .whitespaces)
    }

    static func isAppleRuby(_ path: String) -> Bool {
        path.hasPrefix("/usr/bin/") || path.hasPrefix("/System/")
    }

    /// Vrai si ce chemin mène au Ruby d'Apple, y compris via un lien symbolique.
    private static func isAppleGem(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return [path, resolved].contains { $0 == "/usr/bin/gem" || $0.hasPrefix("/System/") }
    }

    /// Échec explicite quand aucun `gem` utilisable n'existe. Aucune commande
    /// n'est lancée dans ce cas.
    private static func gemUnavailable(_ lookup: GemLookup) -> ShellResult {
        guard lookup == .appleOnly else {
            return ShellResult(stdout: "", stderr: "gem not found", exitCode: -1)
        }
        return ShellResult(stdout: "", stderr: """
            Only Apple's system Ruby was found, and UpKeepy never modifies it.
            No command was run.

            If you installed Ruby with Homebrew, it may not be linked. Check with:
              brew link --overwrite --dry-run ruby
            """, exitCode: -1)
    }

    /// Mises à jour système macOS (`softwareupdate -l`). Lecture seule : on ne
    /// les applique pas ici (sudo requis), on ouvre les Réglages Système.
    static func checkSystem() async -> [String] {
        let result = await Shell.run("softwareupdate -l 2>&1")
        var items: [String] = []
        for raw in result.stdout.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("* Label:") {
                items.append(line
                    .replacingOccurrences(of: "* Label:", with: "")
                    .trimmingCharacters(in: .whitespaces))
            }
        }
        return items
    }

    // MARK: - Actions

    /// Met à jour un seul paquet, selon son gestionnaire.
    /// `onOutput` reçoit la sortie en direct (pour l'affichage de progression).
    static func update(_ package: UpdatePackage,
                       onOutput: ((String) -> Void)? = nil) async -> ShellResult {
        switch package.manager {
        case .homebrew:
            let result = await Shell.run("\(brewPath) upgrade '\(package.name)'", onOutput: onOutput)
            return decorateBrewResult(result, package: package)
        case .homebrewCask:
            // Un cask peut entraîner des formules : le lien peut échouer ici aussi.
            let result = await Shell.run("\(brewPath) upgrade --cask '\(package.name)'", onOutput: onOutput)
            return decorateBrewResult(result, package: package)
        case .npm:
            guard let node = package.node, FileManager.default.isExecutableFile(atPath: node.npm) else {
                return ShellResult(stdout: "", stderr: "npm not found", exitCode: -1)
            }
            // On vise la version exacte plutôt que `@latest` : c'est
            // déterministe et permet une vérification a posteriori.
            let target = Shell.quote("\(package.name)@\(package.newVersion)")
            let result = node.volta == nil
                ? await node.run("install -g \(target)", onOutput: onOutput)
                : await node.runVolta("install \(target)", onOutput: onOutput)
            return await decorateNpmResult(result, package: package, node: node)
        case .gem:
            let lookup = await locateGem()
            guard case .found(let gem) = lookup else { return gemUnavailable(lookup) }
            // `--no-document` : la génération de documentation est inutile ici et
            // peut planter quand plusieurs versions de rdoc cohabitent, alors que
            // le gem est bien installé.
            let result = await runGem(gem, "update '\(package.name)' --no-document", onOutput: onOutput)
            return await decorateGemResult(result, package: package, gem: gem)
        case .system:
            // macOS : pas d'install ciblée ici (sudo), on passe par les Réglages.
            return ShellResult(stdout: "macOS updates are handled in System Settings.",
                               stderr: "", exitCode: 0)
        }
    }

    /// Désinstalle complètement un paquet (action destructive : l'UI doit
    /// demander confirmation avant d'appeler cette méthode).
    static func uninstall(_ package: UpdatePackage,
                          onOutput: ((String) -> Void)? = nil) async -> ShellResult {
        switch package.manager {
        case .homebrew:
            return await Shell.run("\(brewPath) uninstall '\(package.name)'",
                                   onOutput: onOutput)
        case .homebrewCask:
            return await Shell.run("\(brewPath) uninstall --cask '\(package.name)'",
                                   onOutput: onOutput)
        case .npm:
            guard let node = package.node, FileManager.default.isExecutableFile(atPath: node.npm) else {
                return ShellResult(stdout: "", stderr: "npm not found", exitCode: -1)
            }
            return node.volta == nil
                ? await node.run("uninstall -g \(Shell.quote(package.name))", onOutput: onOutput)
                : await node.runVolta("uninstall \(Shell.quote(package.name))", onOutput: onOutput)
        case .gem:
            let lookup = await locateGem()
            guard case .found(let gem) = lookup else { return gemUnavailable(lookup) }
            // `--force` car gem demande sinon confirmation interactive.
            return await runGem(gem, "uninstall '\(package.name)' --force", onOutput: onOutput)
        case .system:
            return ShellResult(stdout: "",
                               stderr: "Not applicable to macOS updates.",
                               exitCode: -1)
        }
    }

    /// Nettoie les anciennes versions Homebrew (lancé en fin de « Tout mettre à jour »).
    static func cleanup() async -> ShellResult {
        guard isHomebrewInstalled else { return ShellResult(stdout: "", stderr: "", exitCode: 0) }
        return await Shell.run("\(brewPath) cleanup")
    }

    /// Réinstalle proprement un cask fantôme (récupère l'app manquante).
    static func reinstallGhost(_ ghost: GhostCask) async -> ShellResult {
        await Shell.run("\(brewPath) reinstall --cask \(ghost.token)")
    }

    /// Supprime la référence fantôme côté Homebrew.
    static func removeGhost(_ ghost: GhostCask) async -> ShellResult {
        await Shell.run("\(brewPath) uninstall --cask --force \(ghost.token)")
    }

    /// Ouvre le volet « Mise à jour de logiciels » des Réglages Système.
    @MainActor
    static func openSoftwareUpdateSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!
        NSWorkspace.shared.open(url)
    }

    /// Enrichit un résultat d'install npm avec :
    ///   • la version réellement installée vs la version visée,
    ///   • un conseil actionnable pour les erreurs connues (node-gyp/distutils).
    /// Le diagnostic est placé en TÊTE du log pour être visible sans scroller.
    private static func decorateNpmResult(_ result: ShellResult,
                                          package: UpdatePackage,
                                          node: NodeInstall) async -> ShellResult {
        let actual = await currentNpmVersion(package.name, node: node) ?? "absent"
        let versionMismatch = actual != package.newVersion
        let combinedLog = result.combined

        // Détection de patterns d'erreur connus → conseil concret.
        var hint: String?
        if combinedLog.contains("No module named 'distutils'") {
            hint = """
            Cause: node-gyp can't find the Python `distutils` module
            (removed in Python 3.12). Fix:
              npm install -g node-gyp@latest
              # then retry the update here
            """
        } else if combinedLog.contains("EACCES") {
            hint = "Cause: permission denied. Check whether you need `sudo`."
        }

        // Si tout va bien (exit 0 + version cible atteinte + pas de hint) → on
        // ne touche pas au résultat : succès propre.
        if result.ok && !versionMismatch && hint == nil { return result }

        var header = ""
        header += "Package: \(package.name)\n"
        header += "Target version    : \(package.newVersion)\n"
        header += "Installed version : \(actual)"
        if versionMismatch { header += "   ⚠️ mismatch" }
        header += "\n"
        if let hint { header += "\n" + hint + "\n" }
        header += "\n== npm log ==============================\n"

        return ShellResult(
            stdout: header + "\n" + result.stdout,
            stderr: result.stderr,
            // Si la version installée correspond à la cible, on respecte le code
            // de sortie d'origine. Sinon on force un échec.
            exitCode: versionMismatch ? max(result.exitCode, 1) : result.exitCode
        )
    }

    /// Lit la version réellement installée d'un paquet npm global.
    /// Renvoie `nil` si npm ne parvient pas à parser l'état (paquet absent ou cassé).
    private static func currentNpmVersion(_ name: String, node: NodeInstall) async -> String? {
        if node.volta != nil {
            let list = await node.runVolta("list all --format plain")
            return parseVoltaList(list.stdout).first { $0.name == name }?.version
        }
        let result = await node.run("list -g \(Shell.quote(name)) --depth=0 --json")
        guard let data = result.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let deps = root["dependencies"] as? [String: Any],
              let info = deps[name] as? [String: Any],
              let version = info["version"] as? String,
              !version.isEmpty else { return nil }
        return version
    }

    /// Même principe que `decorateNpmResult`, pour `gem update` : la commande
    /// sort en 0 avec « Nothing to update » sans rien installer, donc seul l'état
    /// constaté après coup fait foi.
    private static func decorateGemResult(_ result: ShellResult,
                                          package: UpdatePackage,
                                          gem: String) async -> ShellResult {
        let list = await runGem(gem, "list --local --exact '\(package.name)'")
        let actual = parseGemList(list.stdout, name: package.name)
            .max { compareGemVersions($0, $1) == .orderedAscending }
        // Plus récent que la cible convient : une version a pu sortir entre la
        // vérification et l'installation.
        let reached = actual.map {
            compareGemVersions($0, package.newVersion) != .orderedAscending
        } ?? false

        if result.ok && reached { return result }

        var header = ""
        header += "Package: \(package.name)\n"
        header += "Target version    : \(package.newVersion)\n"
        header += "Installed version : \(actual ?? "not found")"
        if !reached { header += "   ⚠️ mismatch" }
        header += "\n"
        header += "\n== gem log ==============================\n"

        return ShellResult(
            stdout: header + "\n" + result.stdout,
            stderr: result.stderr,
            exitCode: reached ? result.exitCode : max(result.exitCode, 1)
        )
    }

    /// Place un diagnostic en tête du log quand Homebrew a installé une formule
    /// sans réussir à la lier. La commande de réparation est seulement proposée :
    /// `--overwrite` écrase des fichiers, la décision revient à l'utilisateur.
    private static func decorateBrewResult(_ result: ShellResult,
                                           package: UpdatePackage) -> ShellResult {
        let failures = parseBrewLinkFailures(result.combined, fallbackFormula: package.name)
        guard !failures.isEmpty else { return result }

        var header = ""
        for failure in failures {
            header += "⚠️ \(failure.formula) was installed but not linked: its commands may be missing.\n"
            if let file = failure.conflictingFile {
                header += """
                Conflicting file: \(file)
                Fix (overwrites conflicting files):
                  brew link --overwrite \(failure.formula)
                Preview what would be overwritten:
                  brew link --overwrite --dry-run \(failure.formula)


                """
            } else {
                // Pas de conflit de fichier (droits, par exemple) : `--overwrite`
                // n'y changerait rien.
                header += "No conflicting file was reported. See the log below, then retry:\n"
                header += "  brew link \(failure.formula)\n\n"
            }
        }
        header += "== brew log =============================\n"

        return ShellResult(stdout: header + "\n" + result.stdout,
                           stderr: result.stderr,
                           exitCode: max(result.exitCode, 1))
    }

    // MARK: - Parsing

    /// Une formule installée par Homebrew mais non liée.
    struct BrewLinkFailure: Equatable {
        let formula: String
        let conflictingFile: String?
    }

    /// Repère les liens échoués dans la sortie de `brew upgrade`. Une même
    /// commande peut en produire plusieurs (la formule et ses dépendances).
    ///
    /// Format, après la ligne « …is not symlinked into /opt/homebrew » :
    ///   Target /opt/homebrew/chemin/du/fichier
    ///   already exists. […]
    ///     brew link --overwrite ruby
    static func parseBrewLinkFailures(_ output: String,
                                      fallbackFormula: String) -> [BrewLinkFailure] {
        output.components(separatedBy: "is not symlinked into").dropFirst().map { block in
            var formula: String?
            var file: String?
            for raw in block.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if file == nil, line.hasPrefix("Target /") {
                    file = String(line.dropFirst("Target ".count))
                } else if formula == nil, line.hasPrefix("brew link ") {
                    // Le nom vient de brew : ce peut être une dépendance.
                    formula = line.split(separator: " ").dropFirst(2)
                        .first { !$0.hasPrefix("-") }.map(String.init)
                }
            }
            return BrewLinkFailure(formula: formula ?? fallbackFormula, conflictingFile: file)
        }
    }

    /// Versions installées d'un gem, d'après `gem list`.
    /// Formats : "bundler (4.1.3, default: 4.1.0, 4.0.24)" et, avec plateforme,
    /// "prism (2.3.0 arm64-darwin, 1.9.0)".
    static func parseGemList(_ output: String, name: String) -> [String] {
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("\(name) ("), line.hasSuffix(")") else { continue }
            return line.dropFirst(name.count + 2).dropLast()
                .components(separatedBy: ",")
                .compactMap { entry in
                    entry.replacingOccurrences(of: "default:", with: "")
                        .split(separator: " ").first.map(String.init)
                }
        }
        return []
    }

    /// Compare deux versions selon l'ordre de RubyGems : segment par segment,
    /// numériquement, un segment alphabétique (préversion) étant inférieur à
    /// tout nombre. Ainsi 1.9 < 1.10, 2.0.rc1 < 2.0 et 1.0 = 1.0.0.
    static func compareGemVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = gemVersionSegments(lhs), right = gemVersionSegments(rhs)
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : "0"
            let b = index < right.count ? right[index] : "0"
            let order: ComparisonResult
            switch (Int(a), Int(b)) {
            case let (x?, y?): order = x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
            case (nil, _?):    order = .orderedAscending
            case (_?, nil):    order = .orderedDescending
            case (nil, nil):   order = a.compare(b)
            }
            if order != .orderedSame { return order }
        }
        return .orderedSame
    }

    /// Découpe "2.1.rc1" en ["2", "1", "rc", "1"], comme le fait RubyGems.
    private static func gemVersionSegments(_ version: String) -> [String] {
        var segments: [String] = []
        var previous: Character?
        for char in version {
            defer { previous = char }
            guard char.isNumber || char.isLetter else { continue }
            if let previous, previous.isNumber == char.isNumber,
               previous.isLetter == char.isLetter {
                segments[segments.count - 1].append(char)
            } else {
                segments.append(String(char))
            }
        }
        // RubyGems ignore les zéros placés juste avant la préversion :
        // 2.0.0.rc2 et 2.0.rc2 désignent la même version.
        if let letter = segments.firstIndex(where: { Int($0) == nil }) {
            let release = segments[..<letter]
            let kept = release.lastIndex { Int($0) != 0 }.map { $0 + 1 } ?? 0
            segments.removeSubrange(kept..<letter)
        }
        return segments
    }

    /// Analyse la sortie de `brew outdated --verbose`.
    /// Formats : "deno (2.8.0) < 2.8.1" ou "bruno (2.13.2) != 3.4.2".
    private static func parseBrewOutdated(_ output: String, manager: PackageManager) -> [UpdatePackage] {
        var result: [UpdatePackage] = []
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let open = line.firstIndex(of: "(") else { continue }
            let name = line[line.startIndex..<open].trimmingCharacters(in: .whitespaces)
            guard let close = line[open...].firstIndex(of: ")") else { continue }

            let current = String(line[line.index(after: open)..<close])
            // En cas de versions multiples ("1.0, 1.1"), on garde la dernière.
            let cleanCurrent = current.split(separator: ",").last
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? current

            let rest = line[line.index(after: close)...]
            let newVersion: String
            if let range = rest.range(of: "!= ") {
                newVersion = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else if let range = rest.range(of: "< ") {
                newVersion = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            } else {
                newVersion = "?"
            }

            result.append(UpdatePackage(name: name, manager: manager,
                                        currentVersion: cleanCurrent, newVersion: newVersion))
        }
        return result
    }
}
