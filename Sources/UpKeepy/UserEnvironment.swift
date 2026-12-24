import Foundation

/// Environnement du terminal de l'utilisateur.
///
/// Une app lancée depuis le Finder ne connaît pas ce que `.zshrc` ajoute au
/// `PATH`. Or c'est là que nvm, fnm, Volta, asdf, mise ou rbenv déclarent leur
/// Node et leur Ruby. Sans cette lecture, UpKeepy ne trouvait pas `npm` chez une
/// bonne partie des développeurs, et annonçait que tout était à jour.
///
/// Méthode (la même que VS Code) : ouvrir le shell de l'utilisateur comme le
/// ferait un terminal, et y lancer UpKeepy avec `--print-environment`. Le binaire
/// répond avec les seules variables utiles, puis s'arrête.
enum UserEnvironment {

    // MARK: - Variables reprises

    /// Seules ces variables sont lues : le reste (jetons, clés) ne sort jamais
    /// du shell. Rien ici ne concerne Homebrew, dont le comportement est inchangé.
    private static let names: Set<String> = [
        "PATH", "GEM_HOME", "GEM_PATH",
        "NVM_DIR", "FNM_DIR", "VOLTA_HOME", "N_PREFIX", "RBENV_ROOT", "NODENV_ROOT",
        "http_proxy", "https_proxy", "no_proxy", "all_proxy",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY",
        "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "SSL_CERT_DIR"
    ]
    private static let prefixes = ["ASDF_", "MISE_", "npm_config_prefix", "NPM_CONFIG_PREFIX"]

    private static func isUseful(_ name: String) -> Bool {
        names.contains(name) || prefixes.contains { name.hasPrefix($0) }
    }

    // MARK: - Côté enfant

    static let printFlag = "--print-environment"
    private static let marker = "__UPKEEPY_ENV__"

    /// Écrit les variables utiles entre deux marqueurs : `.zshrc` peut afficher
    /// ce qu'il veut avant. Appelé avant tout démarrage d'interface.
    static func printForParent() {
        let useful = ProcessInfo.processInfo.environment.filter { isUseful($0.key) }
        let json = (try? JSONSerialization.data(withJSONObject: useful)) ?? Data()
        FileHandle.standardOutput.write(Data(marker.utf8) + json + Data(marker.utf8))
    }

    // MARK: - Côté parent

    private static let lock = NSLock()
    private static var stored: [String: String] = [:]

    /// Dernier environnement lu, vide tant qu'aucune lecture n'a abouti.
    static var current: [String: String] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    /// Vrai si le shell n'a pas répondu à temps. On ne le relance pas avant le
    /// prochain démarrage : chaque vérification attendrait pour rien.
    private static var timedOut = false
    private static var hasTimedOut: Bool {
        lock.lock(); defer { lock.unlock() }
        return timedOut
    }

    /// Relit l'environnement. En cas d'échec ou de dépassement, garde le
    /// précédent : `Shell` complète de toute façon avec les dossiers connus.
    static func refresh() async {
        guard !hasTimedOut, let binary = Bundle.main.executablePath,
              let environment = await read(shell: loginShell, binary: binary) else { return }
        store(environment)
    }

    static func store(_ environment: [String: String]) {
        lock.lock(); defer { lock.unlock() }
        stored = environment
    }

    /// Shell choisi par l'utilisateur dans son compte macOS.
    static var loginShell: String {
        guard let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell else { return "/bin/zsh" }
        let path = String(cString: shell)
        return path.isEmpty ? "/bin/zsh" : path
    }

    static func read(shell: String, binary: String, timeout: TimeInterval = 10) async -> [String: String]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readBlocking(shell: shell, binary: binary, timeout: timeout))
            }
        }
    }

    private static func readBlocking(shell: String, binary: String, timeout: TimeInterval) -> [String: String]? {
        let command = "\(Shell.quote(binary)) \(printFlag)"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // csh et tcsh refusent `-l` accompagné d'autres options.
        process.arguments = shell.hasSuffix("csh") ? ["-ic", command] : ["-ilc", command]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "xterm-256color"
        // Permet à chacun d'écarter une partie de son `.zshrc` pour UpKeepy.
        environment["UPKEEPY_RESOLVING_ENVIRONMENT"] = "1"
        // Oh My Zsh : ni question de mise à jour, ni ouverture de tmux.
        environment["DISABLE_AUTO_UPDATE"] = "true"
        environment["ZSH_TMUX_AUTOSTART"] = "false"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe
        let done = DispatchSemaphore(value: 0)
        let outputLock = NSLock()
        var output = Data()
        // On s'arrête au second marqueur et non à la fin du flux : un programme
        // lancé en fond par `.zshrc` peut garder la sortie ouverte indéfiniment.
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            outputLock.lock(); output.append(chunk); let finished = chunk.isEmpty || parse(output) != nil; outputLock.unlock()
            if finished { handle.readabilityHandler = nil; done.signal() }
        }
        do { try process.run() } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        let answered = done.wait(timeout: .now() + timeout) == .success
        pipe.fileHandleForReading.readabilityHandler = nil
        if !answered, process.isRunning {
            // Un shell interactif ignore SIGTERM. S'il dirige son groupe, on arrête
            // aussi la commande qui le bloquait.
            let pid = process.processIdentifier
            kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
            lock.lock(); timedOut = true; lock.unlock()
        }
        outputLock.lock(); defer { outputLock.unlock() }
        return parse(output)
    }

    /// Extrait le JSON placé entre les deux marqueurs.
    static func parse(_ output: Data) -> [String: String]? {
        let mark = Data(marker.utf8)
        guard let start = output.range(of: mark),
              let end = output.range(of: mark, in: start.upperBound..<output.endIndex) else { return nil }
        return try? JSONSerialization.jsonObject(with: output[start.upperBound..<end.lowerBound]) as? [String: String]
    }
}
