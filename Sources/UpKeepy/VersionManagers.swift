import Foundation

/// Dossiers des gestionnaires de versions, quand le `PATH` du terminal ne suffit
/// pas : lecture impossible, ou nvm chargé seulement à la première utilisation.
enum VersionManagers {

    static func folders(home: String) -> [String] {
        let env = UserEnvironment.current
        let volta = env["VOLTA_HOME"] ?? "\(home)/.volta"
        let asdf = env["ASDF_DATA_DIR"] ?? "\(home)/.asdf"
        let mise = env["MISE_DATA_DIR"] ?? "\(home)/.local/share/mise"
        let rbenv = env["RBENV_ROOT"] ?? "\(home)/.rbenv"
        let nodenv = env["NODENV_ROOT"] ?? "\(home)/.nodenv"
        let fnm = [env["FNM_DIR"], "\(home)/.local/share/fnm", "\(home)/Library/Application Support/fnm", "\(home)/.fnm"]
        let nvm = [env["NVM_DIR"], "\(home)/.nvm", "\(home)/.config/nvm"]

        let folders = nvm.compactMap { $0.flatMap(nvmDefault) }
            + fnm.compactMap { $0.map { "\($0)/aliases/default/bin" } }
            + ["\(volta)/bin", "\(asdf)/shims", "\(mise)/shims", "\(nodenv)/shims", "\(rbenv)/shims"]
        return folders.filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Dossier `bin` de la version par défaut de nvm. L'alias peut désigner une
    /// version (`22`), un autre alias (`lts/jod`) ou un mot (`node`).
    static func nvmDefault(_ root: String) -> String? {
        let versions = "\(root)/versions/node"
        let installed = ((try? FileManager.default.contentsOfDirectory(atPath: versions)) ?? [])
            .filter { $0.hasPrefix("v") }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        guard let latest = installed.last else { return nil }

        var wanted = "default"
        for _ in 0..<5 {
            guard let next = try? String(contentsOfFile: "\(root)/alias/\(wanted)", encoding: .utf8) else { break }
            wanted = next.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let number = wanted.hasPrefix("v") ? wanted : "v\(wanted)"
        let match = installed.last { $0 == number || $0.hasPrefix("\(number).") } ?? latest
        return "\(versions)/\(match)/bin"
    }
}
