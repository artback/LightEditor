import Foundation

/// API keys for Immich servers, in this app's own container, encrypted at rest.
///
/// The system keychain is unreliable for ad-hoc-signed local builds: an item it
/// creates carries an ACL tied to a team-less signing identity, so its value can't
/// be read back (even by `security`). File I/O inside the sandbox works regardless
/// of signing, so the key lives in a File-Protected file there instead — encrypted
/// while the machine is locked, readable while the user is logged in.
enum ImmichKeychain {
    private static var file: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appending(path: "ImmichKeys.json")
    }

    static func save(_ key: String, serverID: String) {
        var table = loadTable()
        table[serverID] = key
        writeTable(table)
    }

    static func load(serverID: String) -> String? {
        loadTable()[serverID]
    }

    static func remove(serverID: String) {
        var table = loadTable()
        table.removeValue(forKey: serverID)
        writeTable(table)
    }

    // MARK: File-backed store

    private static func loadTable() -> [String: String] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private static func writeTable(_ table: [String: String]) {
        do {
            let data = try JSONEncoder().encode(table)
            try data.write(to: file, options: .atomic)
            // Best-effort: encrypt the file at rest. A failure still leaves it inside
            // the sandbox container (isolated to this app), just unencrypted.
            try? FileManager.default.setAttributes([.type: FileProtectionType.complete], ofItemAtPath: file.path)
        } catch {
            // A failed write means the next open re-prompts for the key.
        }
    }
}