import EditorCore
import Foundation
import Synchronization

/// The Immich servers the user connected to, kept on this device.
///
/// The API key itself never goes in this file: it lives in the app's key store
/// under the server's ID (see ImmichKeychain.swift).
final class ImmichServerStore: Sendable {
    private let file: URL
    private let stored: Mutex<[ImmichServer]>

    init(file: URL = ImmichServerStore.defaultFile) {
        self.file = file
        let data = try? Data(contentsOf: file)
        stored = Mutex(data.flatMap { try? JSONDecoder().decode([ImmichServer].self, from: $0) } ?? [])
    }

    static var defaultFile: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return support.appending(path: "ImmichServers.json")
    }

    var all: [ImmichServer] { stored.withLock { $0 } }

    @discardableResult
    func add(_ server: ImmichServer) -> ImmichServer {
        if let existing = all.first(where: { $0.baseURL == server.baseURL }) { return existing }
        try? update { $0.append(server) }
        return server
    }

    func remove(_ server: ImmichServer) {
        try? update { $0.removeAll { $0.id == server.id } }
    }

    private func update(_ change: (inout [ImmichServer]) -> Void) throws {
        let servers = stored.withLock { servers in
            change(&servers)
            return servers
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(servers).write(to: file, options: .atomic)
    }
}