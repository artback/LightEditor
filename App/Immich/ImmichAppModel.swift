import EditorCore
import Foundation
import Observation

/// Everything the Immich addon adds to `AppModel`, kept out of the main file so
/// the addon stays easy to review and upstream.
/// The saved servers and whether the add-server sheet has been asked for.
@MainActor
@Observable
final class ImmichAddon {
    struct DeletedBatch: Equatable, Sendable {
        var ids: [String]
        var count: Int
    }

    @ObservationIgnored private let store = ImmichServerStore()
    private(set) var servers: [ImmichServer]
    var addServerRequested = false
    var filter: ImmichFilter = .all
    /// The photos most recently moved to trash, for the Undo banner.
    var lastDeleted: DeletedBatch?

    init() {
        servers = store.all
    }

    func add(_ server: ImmichServer) -> ImmichServer {
        let added = store.add(server)
        servers = store.all
        return added
    }

    func remove(_ server: ImmichServer) {
        store.remove(server)
        servers = store.all
    }
}

@MainActor
extension AppModel {
    private static var currentImmichServerKey: String { "currentImmichServer" }

    /// The Immich server on screen, when the library is one.
    var immichLibrary: ImmichLibrary? { library as? ImmichLibrary }
    var currentImmichServerID: String? { immichLibrary?.server.id }
    var immichServers: [ImmichServer] { immich.servers }
    /// Set by the sidebar's Add Immich Server; the library view shows the connection sheet.
    var addImmichServerRequested: Bool {
        get { immich.addServerRequested }
        set { immich.addServerRequested = newValue }
    }
    /// Empty-state reason for the current Immich view (error or filter message).
    var libraryEmptyReason: String? { immichLibrary?.emptyReason }

    /// The clipboard chip's source name, never showing an internal cache path.
    func immichClipboardName(_ name: String) -> String {
        if name.hasPrefix("immich-") || name.hasPrefix("mac-") { return "previous photo" }
        return (name as NSString).deletingPathExtension
    }

    /// The active Immich grid filter.
    var immichFilter: ImmichFilter { immich.filter }

    func setImmichFilter(_ filter: ImmichFilter) {
        immich.filter = filter
        immichLibrary?.setFilter(filter)
    }

    /// Checks the server and key without saving or opening: reachability, key
    /// accepted, and a version + album summary on success.
    func testImmichConnection(url: URL, apiKey: String) async throws -> String {
        let client = ImmichClient(server: ImmichServer(name: "test", baseURL: url), apiKey: apiKey)
        try await client.validateKey()
        let version = (try? await client.version()) ?? "unknown"
        let albums = (try? await client.albums())?.count ?? 0
        return "Connected · Immich \(version) · \(albums) album\(albums == 1 ? "" : "s")"
    }

    /// Connects to a new server (checking the key against it) and opens it as the library.
    @discardableResult
    func addImmichServer(name: String, url: URL, apiKey: String) async throws {
        let candidate = ImmichServer(name: name, baseURL: url)
        try await ImmichClient(server: candidate, apiKey: apiKey).validateKey()
        let server = immich.add(candidate)
        ImmichKeychain.save(apiKey, serverID: server.id)
        openImmich(server)
    }

    /// Makes a saved server the library. False when its key isn't stored or a remote
    /// edit is in progress.
    @discardableResult
    func openImmich(_ server: ImmichServer) -> Bool {
        if let remote = remoteLibrary {
            showToast("Disconnect from \(remote.displayName) first")
            return false
        }
        guard let apiKey = ImmichKeychain.load(serverID: server.id) else {
            showToast("Enter the API key for \(server.name) again")
            return false
        }
        UserDefaults.standard.set(server.id, forKey: Self.currentImmichServerKey)
        immich.filter = .all
        use(ImmichLibrary(server: server, apiKey: apiKey))
        return true
    }

    /// Reopens the Immich server that was the library when the app last closed.
    func resumeImmichIfSaved() -> Bool {
        guard let id = UserDefaults.standard.string(forKey: Self.currentImmichServerKey),
              let server = immichServers.first(where: { $0.id == id }) else { return false }
        return openImmich(server)
    }

    /// Forgets a server. Nothing on the server is touched, and the local edits and
    /// originals stay on this device.
    func removeImmich(_ server: ImmichServer) {
        if currentImmichServerID == server.id { useLocalLibrary() }
        immich.remove(server)
        ImmichKeychain.remove(serverID: server.id)
    }

    // MARK: Immich batch management

    func deletePhotos(ids: [String], count: Int) {
        let label = count == 1 ? "Deleting photo" : "Deleting \(count) photos"
        let immich = immichLibrary
        jobs.run(label, detail: "Moving to trash", photos: count) { [weak self] reporter in
            guard let immich else { throw LibraryError.saveFailed("Not connected to an Immich server") }
            try await immich.delete(ids: ids)
            reporter.progress(1.0, detail: "Done")
            await self?.reloadAssets()
            await self?.markImmichDeleted(ids)
        }
    }

    private func markImmichDeleted(_ ids: [String]) {
        let batch = ImmichAddon.DeletedBatch(ids: ids, count: ids.count)
        immich.lastDeleted = batch
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.immich.lastDeleted == batch { self?.immich.lastDeleted = nil }
        }
    }

    /// Puts the last deleted photos back from the server's trash.
    func undoImmichDelete() async {
        guard let batch = immich.lastDeleted else { return }
        immich.lastDeleted = nil
        guard let immichLibrary else { return }
        do {
            try await immichLibrary.restore(ids: batch.ids)
            await reloadAssets()
            showToast(batch.count == 1 ? "Restored photo" : "Restored \(batch.count) photos")
        } catch {
            showToast("Couldn't restore: \(error.localizedDescription)")
        }
    }

    func setFavorite(ids: [String], count: Int, isFavorite: Bool) {
        let label: String
        let detail: String
        if isFavorite {
            label = count == 1 ? "Adding to favorites" : "Adding \(count) photos to favorites"
            detail = "Adding to favorites"
        } else {
            label = count == 1 ? "Removing favorite" : "Removing \(count) favorites"
            detail = "Removing from favorites"
        }
        let immich = immichLibrary
        jobs.run(label, detail: detail, photos: count) { [weak self] reporter in
            guard let immich else { throw LibraryError.saveFailed("Not connected to an Immich server") }
            try await immich.setFavorite(ids: ids, isFavorite: isFavorite)
            reporter.progress(1.0, detail: "Done")
            await self?.reloadAssets()
        }
    }

    func moveToAlbum(ids: [String], albumId: String, albumTitle: String, count: Int) {
        let label = count == 1 ? "Adding to album" : "Adding \(count) photos to album"
        let immich = immichLibrary
        jobs.run(label, detail: "Moving to “\(albumTitle)”", photos: count) { [weak self] reporter in
            guard let immich else { throw LibraryError.saveFailed("Not connected to an Immich server") }
            try await immich.addToAlbum(albumId: albumId, ids: ids)
            reporter.progress(1.0, detail: "Done")
            await self?.reloadAssets()
        }
    }
}

/// Renders edited copies and uploads each one to the Immich server as a new photo.
enum ImmichExporter {
    /// Exports `assets` and uploads every rendered file; returns an empty list
    /// (nothing is left on disk for `share`).
    static func export(
        _ assets: [PhotoAsset],
        from library: any PhotoLibrary,
        options: ExportOptions,
        luts: (any LUTProvider)?,
        detail: @escaping @Sendable (String) -> Void,
        progress: @escaping @Sendable (Double, Int) -> Void
    ) async throws -> [URL] {
        guard let immich = library as? ImmichLibrary else { throw CancellationError() }
        let directory = FileManager.default.temporaryDirectory.appending(path: "Exports/\(UUID().uuidString)", directoryHint: .isDirectory)
        _ = try await BulkExporter.export(
            assets, from: library, options: options, luts: luts, into: directory,
            detail: detail,
            onFile: { file, index in
                detail("Saving \(index + 1) of \(assets.count) to \(immich.server.name)")
                try await immich.upload(file: file)
                try? FileManager.default.removeItem(at: file)
            },
            progress: progress
        )
        try? FileManager.default.removeItem(at: directory)
        return []
    }
}