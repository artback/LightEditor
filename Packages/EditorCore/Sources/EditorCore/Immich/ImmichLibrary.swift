import CoreGraphics
import Foundation
import ImageIO
import Synchronization

/// One member of a RAW/JPEG pair, offered in the tile's context menu.
public struct ImmichVariant: Sendable, Identifiable {
    public let asset: PhotoAsset
    public let label: String
    public var id: String { asset.id }

    public init(asset: PhotoAsset, label: String) {
        self.asset = asset
        self.label = label
    }
}

/// Quick filters for the Immich grid (Photomator-style chips).
public enum ImmichFilter: String, Sendable, CaseIterable, Hashable {
    case all, raw, jpg, videos, favorites, edited

    public var title: String {
        switch self {
        case .all: "All"
        case .raw: "RAW"
        case .jpg: "JPG"
        case .videos: "Videos"
        case .favorites: "Favorites"
        case .edited: "Edited"
        }
    }

    public var systemImage: String {
        switch self {
        case .all: "square.grid.2x2"
        case .raw: "camera.aperture"
        case .jpg: "photo"
        case .videos: "video"
        case .favorites: "heart"
        case .edited: "slider.horizontal.3"
        }
    }
}

/// An Immich server as a library: browse its albums and photos, open originals
/// (RAW included) into the editor, and keep the edits on this device with the
/// rendered results stored locally.
///
/// The server's files are never modified. Saving stores the recipe and the render
/// on this device (so the grid shows the edited photo and reopening it continues
/// the edit); sending the rendered copy to the server is a separate upload.
public final class ImmichLibrary: PhotoLibrary, @unchecked Sendable {
    public let server: ImmichServer
    private let client: ImmichClient
    private let edits: ImmichEditStore
    private let originals: OriginalsCache
    private let thumbnails: ImmichThumbnailCache
    private let metadata: ImmichMetadataCache
    private let continuations = NSLock()
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private let browseErrorStorage = Mutex<String?>(nil)
    private let scopes = Mutex<[String: ScopeState]>([:])
    private let metaIndex = Mutex<[String: ImmichAsset]>([:])
    private let pairIndex = Mutex<[String: [ImmichAsset]]>([:])
    private let filterStorage = Mutex<ImmichFilter>(.all)

    /// One browse scope's paged metadata, newest first.
    private struct ScopeState: Sendable {
        var items: [ImmichAsset] = []
        var nextPage: Int?
        var started = false
        var loadingMore = false
    }

    private static let pageSize = 250

    /// The last reason the current album couldn't load; cleared on a successful load.
    public var browseError: String? { browseErrorStorage.withLock { $0 } }

    /// The grid filter currently applied.
    public var filter: ImmichFilter { filterStorage.withLock { $0 } }

    public func setFilter(_ newFilter: ImmichFilter) {
        let changed = filterStorage.withLock { current -> Bool in
            guard current != newFilter else { return false }
            current = newFilter
            return true
        }
        if changed { notify() }
    }

    /// Empty-state reason: a browse error, or a message when the filter hides everything.
    public var emptyReason: String? {
        if let error = browseError { return error }
        let filter = filterStorage.withLock { $0 }
        return filter == .all ? nil : "No photos match “\(filter.title)”."
    }

    /// A short label for an asset's kind: "RAW", "JPG", "VIDEO", etc.
    public func kindLabel(for assetID: String) -> String? {
        metaIndex.withLock { $0[assetID]?.kindLabel }
    }

    /// The original file name as the camera/server named it, for grid captions.
    public func originalFileName(for assetID: String) -> String? {
        metaIndex.withLock { $0[assetID]?.originalFileName.isEmpty == false ? $0[assetID]?.originalFileName : nil }
    }

    /// The RAW/JPEG (or other) members of an asset's pair, RAW first, when the
    /// library holds more than one file with the same folder and base name.
    public func variants(for assetID: String) -> [ImmichVariant] {
        let members = pairIndex.withLock { $0[assetID] }
        guard let members, members.count > 1 else { return [] }
        let edited = edits.editedIDs()
        return members.map { member in
            let ext = member.fileExt.uppercased()
            let label = member.isRAW ? "Open \(ext) (RAW)" : "Open \(ext)"
            return ImmichVariant(asset: Self.photoAsset(from: member, edited: edited.contains(member.id)), label: label)
        }
    }

    public init(server: ImmichServer, apiKey: String) {
        self.server = server
        self.client = ImmichClient(server: server, apiKey: apiKey)
        self.edits = ImmichEditStore(server: server)
        self.originals = OriginalsCache(directory: URL.cachesDirectory.appending(path: "Originals/Immich/\(server.id)", directoryHint: .isDirectory))
        self.thumbnails = ImmichThumbnailCache(serverID: server.id)
        self.metadata = ImmichMetadataCache(serverID: server.id)
    }

    public var displayName: String { server.name }

    public func authorizationStatus() -> LibraryAuthorization { .authorized }
    public func requestAuthorization() async -> LibraryAuthorization { .authorized }

    public func albums() async -> [LibraryAlbum] {
        let albums = (try? await client.albums()) ?? []
        return [.recents, .favorites] + albums.map { .user(id: $0.id, title: $0.name) }
    }

    public func assets(in album: LibraryAlbum) async -> AssetList {
        switch album {
        case .raw, .recentlyEdited:
            // No server analog: "RAW" is handled by pairing/shown as badges, and
            // "Recently Edited" is this device's local edit set.
            return .empty
        case .recents:
            return await loadScope(.recents, key: "recents")
        case .favorites:
            return await loadScope(.favorites, key: "favorites")
        case .user(let id, _):
            return await loadScope(.album(id: id), key: "album:\(id)")
        }
    }

    /// Loads the first page of a scope, with the rest paging in progressively in
    /// the background (each page notifies observers, so the grid grows as it loads).
    private func loadScope(_ filter: TimelineFilter, key: String) async -> AssetList {
        let started = scopes.withLock { $0[key]?.started ?? false }
        if !started {
            if !startFromDiskCache(filter: filter, key: key) {
                do {
                    let first = try await client.searchAssets(page: 1, size: Self.pageSize, filter: filter)
                    browseErrorStorage.withLock { $0 = nil }
                    scopes.withLock { cache in
                        var state = cache[key] ?? ScopeState()
                        state.items = first.items
                        state.nextPage = first.nextPage
                        state.started = true
                        cache[key] = state
                    }
                    persistScope(key)
                } catch {
                    browseErrorStorage.withLock { $0 = error.localizedDescription }
                    return .empty
                }
            }
        }
        let items = scopes.withLock { $0[key]?.items ?? [] }
        let photos = makePhotos(from: items)
        startLoadingMore(filter: filter, key: key)
        return AssetList(photos)
    }

    /// Seeds a scope from the on-disk metadata snapshot so the grid shows
    /// instantly on cold launch. An old snapshot is still shown, then refreshed.
    private func startFromDiskCache(filter: TimelineFilter, key: String) -> Bool {
        guard let snapshot = metadata.load(key: key), !snapshot.items.isEmpty else { return false }
        let stale = Date().timeIntervalSince(snapshot.savedAt) > ImmichMetadataCache.maxAge
        let installed = scopes.withLock { cache -> Bool in
            if cache[key]?.started == true { return false }
            var state = cache[key] ?? ScopeState()
            state.items = snapshot.items
            state.nextPage = stale ? nil : snapshot.nextPage
            state.started = true
            cache[key] = state
            return true
        }
        guard installed else { return true }
        browseErrorStorage.withLock { $0 = nil }
        if stale {
            Task { [weak self] in await self?.refreshScopeFromScratch(filter: filter, key: key) }
        }
        return true
    }

    private func refreshScopeFromScratch(filter: TimelineFilter, key: String) async {
        guard let first = try? await client.searchAssets(page: 1, size: Self.pageSize, filter: filter) else { return }
        scopes.withLock { cache in
            guard var state = cache[key] else { return }
            state.items = first.items
            state.nextPage = first.nextPage
            state.loadingMore = false
            cache[key] = state
        }
        persistScope(key)
        notify()
    }

    private func persistScope(_ key: String) {
        guard let snapshot = scopes.withLock({ cache -> ImmichMetadataSnapshot? in
            guard let state = cache[key], state.started, !state.items.isEmpty else { return nil }
            return ImmichMetadataSnapshot(items: state.items, nextPage: state.nextPage, savedAt: Date())
        }) else { return }
        metadata.scheduleSave(snapshot, key: key)
    }

    private func persistAllScopes() {
        let keys = scopes.withLock { Array($0.keys) }
        for key in keys { persistScope(key) }
    }

    /// Groups RAW+JPEG pairs into one tile (RAW preferred, matching Photomator),
    /// records each pair for the context menu, applies the active filter, and
    /// rebuilds the tile list.
    private func makePhotos(from items: [ImmichAsset]) -> [PhotoAsset] {
        let edited = edits.editedIDs()
        let filter = filterStorage.withLock { $0 }
        var order: [String] = []
        var reps: [String: ImmichAsset] = [:]
        var members: [String: [ImmichAsset]] = [:]
        var meta: [String: ImmichAsset] = [:]
        for item in items {
            meta[item.id] = item
            let key = item.pairingKey ?? "id:\(item.id)"
            if let existing = reps[key] {
                var list = members[key] ?? [existing]
                if !list.contains(where: { $0.id == item.id }) { list.append(item) }
                members[key] = list
                if item.isRAW && !existing.isRAW { reps[key] = item }
            } else {
                reps[key] = item
                members[key] = [item]
                order.append(key)
            }
        }
        metaIndex.withLock { $0 = meta }
        var pairs: [String: [ImmichAsset]] = [:]
        var photos: [PhotoAsset] = []
        for key in order {
            guard let baseRep = reps[key] else { continue }
            let all = (members[key] ?? [baseRep]).sorted { lhs, rhs in
                if lhs.isRAW != rhs.isRAW { return lhs.isRAW }
                return lhs.id < rhs.id
            }
            guard Self.matches(filter, members: all, edited: edited) else { continue }
            var rep = baseRep
            if filter == .jpg, let jpg = all.first(where: { $0.kindLabel == "JPG" }) {
                rep = jpg
            }
            if all.count > 1 {
                for member in all { pairs[member.id] = all }
            }
            photos.append(Self.photoAsset(from: rep, edited: edited.contains(rep.id)))
        }
        pairIndex.withLock { $0 = pairs }
        return photos
    }

    private static func matches(_ filter: ImmichFilter, members: [ImmichAsset], edited: Set<String>) -> Bool {
        switch filter {
        case .all: true
        case .raw: members.contains { $0.isRAW }
        case .jpg: members.contains { $0.type == .image && $0.kindLabel == "JPG" }
        case .videos: members.contains { $0.type == .video }
        case .favorites: members.contains { $0.isFavorite }
        case .edited: members.contains { edited.contains($0.id) }
        }
    }

    private static func photoAsset(from asset: ImmichAsset, edited: Bool) -> PhotoAsset {
        PhotoAsset(
            id: asset.id,
            creationDate: asset.fileCreatedAt,
            modificationDate: asset.fileModifiedAt,
            pixelWidth: asset.width,
            pixelHeight: asset.height,
            hasAdjustments: edited,
            isFavorite: asset.isFavorite
        )
    }

    /// Loads the remaining pages of a scope in the background, notifying after
    /// each one so the grid extends.
    private func startLoadingMore(filter: TimelineFilter, key: String) {
        let shouldStart = scopes.withLock { cache -> Bool in
            guard var state = cache[key] else { return false }
            guard state.nextPage != nil, !state.loadingMore else { return false }
            state.loadingMore = true
            cache[key] = state
            return true
        }
        guard shouldStart else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { self.scopes.withLock { $0[key]?.loadingMore = false } }
            while let page = self.scopes.withLock({ $0[key]?.nextPage }) {
                do {
                    let result = try await self.client.searchAssets(page: page, size: Self.pageSize, filter: filter)
                    self.scopes.withLock { cache in
                        guard var state = cache[key] else { return }
                        let known = Set(state.items.map(\.id))
                        state.items.append(contentsOf: result.items.filter { !known.contains($0.id) })
                        state.nextPage = result.nextPage
                        cache[key] = state
                    }
                    self.persistScope(key)
                    self.notify()
                    if result.items.isEmpty { break }
                } catch {
                    break
                }
            }
        }
    }

    // MARK: Thumbnails

    private func decodeCached(_ data: Data, key: String, maxPixelSize: Int?) -> CGImage? {
        let cacheKey = "\(key)|\(maxPixelSize ?? 0)"
        if let image = thumbnails.image(forKey: cacheKey) { return image }
        guard let image = Self.image(data, maxPixelSize: maxPixelSize) else { return nil }
        thumbnails.storeImage(image, forKey: cacheKey)
        return image
    }

    private func thumbnailData(for assetID: String) async -> Data? {
        if let data = thumbnails.data(assetID: assetID, variant: "thumb") { return data }
        guard let data = try? await client.thumbnail(id: assetID) else { return nil }
        thumbnails.store(data, assetID: assetID, variant: "thumb")
        return data
    }

    private func previewData(for assetID: String) async -> Data? {
        if let data = thumbnails.data(assetID: assetID, variant: "preview") { return data }
        guard let data = try? await client.preview(id: assetID) else { return nil }
        thumbnails.store(data, assetID: assetID, variant: "preview")
        return data
    }

    public func thumbnail(for asset: PhotoAsset, pixelSize: CGSize) async -> CGImage? {
        let size = Int(max(pixelSize.width, pixelSize.height))
        if asset.hasAdjustments, let rendered = edits.renderedData(for: asset.id) {
            let bytes = edits.renderedBytes(for: asset.id) ?? 0
            return decodeCached(rendered, key: "rendered:\(asset.id):\(bytes)", maxPixelSize: size)
        }
        guard let data = await thumbnailData(for: asset.id) else { return nil }
        return decodeCached(data, key: "thumb:\(asset.id)", maxPixelSize: size)
    }

    /// Small thumbnail first as a stand-in, then the bigger preview as the sharp tile.
    public func thumbnails(for asset: PhotoAsset, pixelSize: CGSize) -> AsyncStream<ThumbnailUpdate> {
        AsyncStream { continuation in
            let task = Task { [weak self] in
                guard let self else { return }
                let size = Int(max(pixelSize.width, pixelSize.height))
                if asset.hasAdjustments, let rendered = edits.renderedData(for: asset.id) {
                    let bytes = edits.renderedBytes(for: asset.id) ?? 0
                    if let image = decodeCached(rendered, key: "rendered:\(asset.id):\(bytes)", maxPixelSize: size) {
                        continuation.yield(ThumbnailUpdate(image: image, isDegraded: false))
                    }
                    continuation.finish()
                    return
                }
                let assetSize = CGSize(width: asset.pixelWidth, height: asset.pixelHeight)
                if let data = await thumbnailData(for: asset.id), let image = decodeCached(data, key: "thumb:\(asset.id)", maxPixelSize: size) {
                    let sharp = ThumbnailQuality.isSharpEnough(
                        imageSize: CGSize(width: image.width, height: image.height),
                        requested: pixelSize, assetSize: assetSize, isDegraded: false
                    )
                    continuation.yield(ThumbnailUpdate(image: image, isDegraded: !sharp))
                    if sharp {
                        continuation.finish()
                        return
                    }
                }
                if let data = await previewData(for: asset.id), let image = decodeCached(data, key: "preview:\(asset.id)", maxPixelSize: size) {
                    continuation.yield(ThumbnailUpdate(image: image, isDegraded: false))
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    public func quickPreview(for asset: PhotoAsset, maxPixelSize: Int) async -> CGImage? {
        if asset.hasAdjustments, let rendered = edits.renderedData(for: asset.id) {
            let bytes = edits.renderedBytes(for: asset.id) ?? 0
            return decodeCached(rendered, key: "rendered:\(asset.id):\(bytes)", maxPixelSize: maxPixelSize)
        }
        guard let data = await previewData(for: asset.id) else { return nil }
        return decodeCached(data, key: "preview:\(asset.id)", maxPixelSize: maxPixelSize)
    }

    // MARK: Editing

    public func beginEditing(_ asset: PhotoAsset, progress: @escaping @Sendable (Double) -> Void) async throws -> EditingSession {
        progress(0)
        let detail: ImmichAsset
        if let cached = metaIndex.withLock({ $0[asset.id] }), !cached.originalFileName.isEmpty {
            detail = cached
        } else {
            detail = try await client.asset(id: asset.id)
            metaIndex.withLock { $0[asset.id] = detail }
        }
        let name = Self.cacheName(for: detail, asset: asset, server: server)
        // The session's filename is what the editor shows and uses to name exports;
        // the cache file above stays under our own prefix so libraries can't collide.
        let displayName = detail.originalFileName.isEmpty ? name : detail.originalFileName
        let client = client
        let file = try await originals.file(named: name) { destination in
            try await client.original(id: asset.id, into: destination)
        }
        progress(1)
        return EditingSession(asset: asset, filename: displayName, original: PhotoSource(url: file), stored: edits.storedEdit(for: asset.id))
    }

    /// The cached original's name, carrying the extension of the file that will
    /// actually be written. ImageIO types a file by its name before its bytes, so a
    /// RAW downloaded under a JPEG name would be read as a plain image.
    private static func cacheName(for detail: ImmichAsset, asset: PhotoAsset, server: ImmichServer) -> String {
        let name = detail.originalFileName.isEmpty ? "\(asset.id).\(detail.fileExt)" : detail.originalFileName
        let fileExtension = URL(fileURLWithPath: name).pathExtension.isEmpty ? detail.fileExt : URL(fileURLWithPath: name).pathExtension
        return "immich-\(server.id)-\(asset.id).\(fileExtension.lowercased())"
    }

    public func storedEdit(for asset: PhotoAsset) async -> StoredEdit {
        edits.storedEdit(for: asset.id)
    }

    public func save(_ session: EditingSession, recipe: Recipe, rendered: Data, format: ExportFormat) async throws {
        try edits.save(recipe: recipe, rendered: rendered, for: session.asset.id)
        notify()
    }

    public func saveBatch(_ edits: [PendingEdit]) async throws {
        for edit in edits {
            try self.edits.save(recipe: edit.recipe, rendered: edit.rendered, for: edit.session.asset.id)
        }
        notify()
    }

    public func savedImageBytes(for asset: PhotoAsset) async -> Int? {
        edits.renderedBytes(for: asset.id)
    }

    public func revert(_ asset: PhotoAsset) async throws {
        edits.remove(asset.id)
        notify()
    }

    public func addPhoto(fileAt url: URL, rawAlternate: URL?) async throws {
        throw LibraryError.saveFailed("Importing photos to Immich isn't supported yet")
    }

    public func discardLocalCopy(of asset: PhotoAsset) async {
        await originals.discard(prefix: "immich-\(server.id)-\(asset.id)")
    }

    /// Uploads a rendered file to the server as a new photo ("final save").
    public func upload(file: URL, dateTime: Date? = nil) async throws {
        _ = try await client.upload(file: file, dateTime: dateTime)
    }

    /// The user's albums on the server.
    public func albums() async throws -> [ImmichAlbum] {
        try await client.albums()
    }

    // MARK: Batch management

    /// Soft-delete assets: moves them to trash on the server.
    public func delete(ids: [String]) async throws {
        try await client.delete(ids: ids)
        for id in ids { thumbnails.remove(assetID: id) }
        let deleted = Set(ids)
        scopes.withLock { cache in
            for key in Array(cache.keys) {
                guard var state = cache[key] else { continue }
                state.items.removeAll { deleted.contains($0.id) }
                cache[key] = state
            }
        }
        persistAllScopes()
        notify()
    }

    /// Restores assets from trash on the server.
    public func restore(ids: [String]) async throws {
        try await client.restore(ids: ids)
        resetCaches()
        notify()
    }

    /// Sets favorite status on the server for each asset.
    public func setFavorite(ids: [String], isFavorite: Bool) async throws {
        try await client.toggleFavorite(ids: ids, isFavorite: isFavorite)
        let target = Set(ids)
        scopes.withLock { cache in
            for key in Array(cache.keys) {
                guard var state = cache[key] else { continue }
                for index in state.items.indices where target.contains(state.items[index].id) {
                    state.items[index].isFavorite = isFavorite
                }
                cache[key] = state
            }
        }
        persistAllScopes()
        notify()
    }

    /// Moves assets to an album.
    public func addToAlbum(albumId: String, ids: [String]) async throws {
        try await client.addToAlbum(albumIds: [albumId], assetIds: ids)
        let key = "album:\(albumId)"
        scopes.withLock { $0[key] = nil }
        metadata.remove(key: key)
        notify()
    }

    /// Removes assets from an album.
    public func removeFromAlbum(albumId: String, ids: [String]) async throws {
        try await client.removeFromAlbum(albumId: albumId, assetIds: ids)
        let key = "album:\(albumId)"
        scopes.withLock { $0[key] = nil }
        metadata.remove(key: key)
        notify()
    }

    private func resetCaches() {
        scopes.withLock { $0.removeAll() }
        metaIndex.withLock { $0.removeAll() }
        pairIndex.withLock { $0.removeAll() }
        metadata.clear()
    }

    public func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let id = UUID()
            continuations.withLock { observers[id] = continuation }
            continuation.onTermination = { @Sendable [weak self] _ in
                self?.continuations.withLock { _ = self?.observers.removeValue(forKey: id) }
            }
        }
    }

    func notify() {
        continuations.withLock { observers.values.forEach { $0.yield() } }
    }

    /// The image in `data`, optionally downsized for a grid tile.
    private static func image(_ data: Data, maxPixelSize: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var options: [CFString: Any] = [:]
        if let maxPixelSize {
            options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
            options[kCGImageSourceCreateThumbnailWithTransform] = true
            options[kCGImageSourceThumbnailMaxPixelSize] = maxPixelSize
        }
        return CGImageSourceCreateImageAtIndex(source, 0, options.isEmpty ? nil : options as CFDictionary)
    }
}