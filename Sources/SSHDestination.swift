import Foundation

/// Only the OpenSSH destination and an optional port are stored. Credentials stay in SSH.
struct SSHDestination: Hashable, Sendable, Identifiable {
    let host: String
    let port: Int?

    init?(host: String, port: String = "") {
        let host = host.trimmingCharacters(in:.whitespaces)
        let port = port.trimmingCharacters(in:.whitespaces)
        // The destination is also included in the command copied to the clipboard.
        // Keep options, shell syntax and control characters out of both paths.
        guard host.utf8.count <= 320,
              host.range(of:#"\A(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*\z"#,
                         options:.regularExpression) != nil else { return nil }
        self.host = host
        if port.isEmpty {
            self.port = nil
        } else {
            guard port.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(port), (1...65535).contains(number) else { return nil }
            self.port = number
        }
    }

    init?(id: String) {
        let parts = id.split(separator:":",maxSplits:1,omittingEmptySubsequences:false)
        self.init(host:String(parts[0]),port:parts.count == 2 ? String(parts[1]) : "")
        guard self.id == id else { return nil }
    }

    var id: String { host + (port.map { ":\($0)" } ?? "") }
    var label: String { id == "Mac" ? "Mac (SSH)" : id }
    var arguments: [String] { (port.map { ["-p",String($0)] } ?? []) + [host] }
}

/// Keep the selected host and the list together so a deleted host cannot be restored.
struct SSHRegistry {
    static let key = "sshConnections"
    let destinations: [SSHDestination]
    let active: SSHDestination?

    init(defaults: UserDefaults) {
        if let settings = defaults.dictionary(forKey:Self.key) {
            var seen = Set<String>()
            let hosts = (settings["hosts"] as? [String] ?? []).compactMap(SSHDestination.init(id:))
                .filter { seen.insert($0.id).inserted }
            destinations = hosts
            active = hosts.first { $0.id == settings["selected"] as? String }
        } else if defaults.object(forKey:Self.key) == nil, defaults.bool(forKey:"myDesktop"),
                  let legacy = SSHDestination(host:"myDesktop") {
            // Only users who enabled the old integration keep that connection.
            destinations = [legacy]
            active = legacy
        } else {
            destinations = []
            active = nil
        }
    }

    static func save(_ destinations: [SSHDestination], active: SSHDestination?, to defaults: UserDefaults) {
        defaults.set(["hosts":destinations.map(\.id),"selected":active?.id ?? ""] as [String:Any],forKey:key)
    }
}
