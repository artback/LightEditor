import Foundation

/// The metadata paging snapshot for one browse scope, written to disk so the
/// grid opens instantly on cold launch before the server answers.
struct ImmichMetadataSnapshot: Codable, Sendable {
    var items: [ImmichAsset]
    var nextPage: Int?
    var savedAt: Date
}

/// Per-server disk cache of browse-scope metadata (the search pages the grid is
/// built from). Saves are debounced and coalesced per scope.
final class ImmichMetadataCache: @unchecked Sendable {
    /// A snapshot older than this is shown first and refreshed from the server.
    static let maxAge: TimeInterval = 6 * 3600

    private let directory: URL
    private let lock = NSLock()
    private var pendingSnapshots: [String: ImmichMetadataSnapshot] = [:]
    private var pendingTasks: [String: Task<Void, Never>] = [:]

    init(serverID: String) {
        let base = URL.cachesDirectory.appending(path: "ImmichMetadata/\(serverID)", directoryHint: .isDirectory)
        directory = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    func load(key: String) -> ImmichMetadataSnapshot? {
        guard let data = try? Data(contentsOf: file(key)), let snapshot = try? JSONDecoder().decode(ImmichMetadataSnapshot.self, from: data) else {
            return nil
        }
        return snapshot
    }

    func scheduleSave(_ snapshot: ImmichMetadataSnapshot, key: String) {
        lock.lock()
        pendingSnapshots[key] = snapshot
        if pendingTasks[key] == nil {
            pendingTasks[key] = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.flush(key)
            }
        }
        lock.unlock()
    }

    private func flush(_ key: String) {
        lock.lock()
        let snapshot = pendingSnapshots.removeValue(forKey: key)
        pendingTasks[key] = nil
        lock.unlock()
        if let snapshot { write(snapshot, key: key) }
    }

    func remove(key: String) {
        lock.lock()
        pendingSnapshots[key] = nil
        pendingTasks[key]?.cancel()
        pendingTasks[key] = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: file(key))
    }

    func clear() {
        lock.lock()
        for task in pendingTasks.values { task.cancel() }
        pendingTasks.removeAll()
        pendingSnapshots.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func write(_ snapshot: ImmichMetadataSnapshot, key: String) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: file(key), options: .atomic)
    }

    private func file(_ key: String) -> URL {
        directory.appending(path: "\(key.replacingOccurrences(of: ":", with: "-")).json")
    }
}