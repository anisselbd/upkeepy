import Foundation

/// Résultat d'une commande shell.
struct ShellResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32

    var ok: Bool { exitCode == 0 }

    /// Sortie combinée (utile pour les journaux affichés à l'utilisateur).
    var combined: String {
        var parts: [String] = []
        let out = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !out.isEmpty { parts.append(out) }
        if !err.isEmpty { parts.append(err) }
        return parts.joined(separator: "\n")
    }
}

/// Exécution de commandes shell pour une app GUI.
///
/// Une app lancée depuis le Finder **n'hérite pas** du `PATH` du shell de
/// l'utilisateur. On part donc de celui de son terminal (`UserEnvironment`),
/// complété par les emplacements usuels au cas où sa lecture échoue.
enum Shell {
    /// Dossiers où chercher un exécutable, du plus prioritaire au moins prioritaire.
    static var searchFolders: [String] {
        let home = NSHomeDirectory()
        let terminal = (UserEnvironment.current["PATH"] ?? "").components(separatedBy: ":")
        let usual = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin",
            "/usr/local/bin", "/usr/local/sbin",
            "\(home)/.npm-global/bin",
            "\(home)/.local/bin"
        ]
        let system = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":")
        var seen: Set<String> = []
        // Un chemin relatif dans le PATH dépendrait du dossier courant : écarté.
        return (terminal + usual + VersionManagers.folders(home: home) + system + inherited)
            .filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    /// Cherche un exécutable. Renvoie son chemin absolu.
    static func which(_ binary: String) -> String? { all(binary).first }

    /// Tous les exécutables de ce nom, dans l'ordre des dossiers.
    static func all(_ binary: String) -> [String] {
        searchFolders.map { "\($0)/\(binary)" }.filter { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Protège un chemin ou un nom pour zsh.
    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Exécute une commande via `/bin/zsh -c` et renvoie son résultat.
    ///
    /// Si `onOutput` est fourni, il est appelé en continu (depuis un thread de
    /// fond) avec chaque morceau de sortie, utile pour afficher la progression
    /// en direct. La sortie complète reste accumulée pour le `ShellResult` final.
    /// `firstInPath` place un dossier en tête du `PATH` pour cette commande.
    static func run(_ command: String,
                    firstInPath: String? = nil,
                    onOutput: ((String) -> Void)? = nil) async -> ShellResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-c", command]

                // asdf et mise lisent les versions choisies depuis le dossier courant.
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

                var env = ProcessInfo.processInfo.environment
                env.merge(UserEnvironment.current) { _, terminal in terminal }
                env["PATH"] = ([firstInPath].compactMap { $0 } + searchFolders).joined(separator: ":")
                env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
                env["HOMEBREW_NO_ENV_HINTS"] = "1"
                process.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                let lock = NSLock()
                var outData = Data()
                var errData = Data()

                if let onOutput {
                    // Mode streaming : on lit au fil de l'eau via readabilityHandler.
                    let outHandle = outPipe.fileHandleForReading
                    let errHandle = errPipe.fileHandleForReading
                    outHandle.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        guard !chunk.isEmpty else { return }
                        lock.lock(); outData.append(chunk); lock.unlock()
                        if let text = String(data: chunk, encoding: .utf8) { onOutput(text) }
                    }
                    errHandle.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        guard !chunk.isEmpty else { return }
                        lock.lock(); errData.append(chunk); lock.unlock()
                        if let text = String(data: chunk, encoding: .utf8) { onOutput(text) }
                    }
                    do {
                        try process.run()
                    } catch {
                        continuation.resume(returning: ShellResult(
                            stdout: "", stderr: error.localizedDescription, exitCode: -1))
                        return
                    }
                    process.waitUntilExit()
                    outHandle.readabilityHandler = nil
                    errHandle.readabilityHandler = nil
                    // Vide les éventuelles données restantes.
                    let remOut = outHandle.readDataToEndOfFile()
                    let remErr = errHandle.readDataToEndOfFile()
                    lock.lock(); outData.append(remOut); errData.append(remErr); lock.unlock()
                } else {
                    // Mode simple : lecture concurrente pour éviter tout blocage.
                    do {
                        try process.run()
                    } catch {
                        continuation.resume(returning: ShellResult(
                            stdout: "", stderr: error.localizedDescription, exitCode: -1))
                        return
                    }
                    let group = DispatchGroup()
                    group.enter()
                    DispatchQueue.global().async {
                        let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                        lock.lock(); outData = d; lock.unlock(); group.leave()
                    }
                    group.enter()
                    DispatchQueue.global().async {
                        let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                        lock.lock(); errData = d; lock.unlock(); group.leave()
                    }
                    process.waitUntilExit()
                    group.wait()
                }

                continuation.resume(returning: ShellResult(
                    stdout: String(data: outData, encoding: .utf8) ?? "",
                    stderr: String(data: errData, encoding: .utf8) ?? "",
                    exitCode: process.terminationStatus
                ))
            }
        }
    }
}
