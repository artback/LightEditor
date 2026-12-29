import Foundation
import UniformTypeIdentifiers

/// An Immich server, the REST API behind it, and the settings to reach it.
///
/// The base URL is whatever the server serves the app from, subpath included.
/// The API sits under the same origin the web app uses, at `/api`.
public struct ImmichServer: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var baseURL: URL

    public init(name: String, baseURL: URL) {
        self.name = name
        self.baseURL = baseURL
        self.id = Self.stableID(for: baseURL)
    }

    /// Stable for a given URL, so re-adding the same server (or rotating its API
    /// key) keeps the same id and the staged edits that live under it survive.
    private static func stableID(for url: URL) -> String {
        var hash: UInt64 = 0xcbf29ce484222325  // FNV-1a
        for byte in url.absoluteString.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}

/// One photo on the server. Only the fields the library layer shows or needs.
public struct ImmichAsset: Sendable, Hashable, Codable {
    public var id: String
    public var type: AssetType
    /// The extension of the file, e.g. "ARW", "JPG", "HEIC".
    public var fileExt: String
    public var originalFileName: String
    public var fileCreatedAt: Date?
    public var fileModifiedAt: Date?
    public var width: Int
    public var height: Int
    public var isFavorite: Bool
    /// The asset's path on the server, e.g. `/photos/2026-12-26/L1030164.DNG`.
    /// The folder + base name identify a RAW+JPEG pair.
    public var originalPath: String?

    public enum AssetType: String, Sendable, Codable { case image = "IMAGE", video = "VIDEO", other }

    public var isRAW: Bool {
        UTType(filenameExtension: fileExt.lowercased())?.conforms(to: .rawImage) ?? false
    }

    /// Short grid label: "RAW" for raw files, "JPG"/"HEIC"/etc for others,
    /// "VIDEO" for videos.
    public var kindLabel: String {
        if type == .video { return "VIDEO" }
        if isRAW { return "RAW" }
        let ext = fileExt.uppercased()
        return ext == "JPEG" ? "JPG" : ext
    }

    /// Identifies a RAW+JPEG pair: same folder and same base name (when the path
    /// is known), or the base name alone.
    public var pairingKey: String? {
        guard !originalFileName.isEmpty else { return nil }
        let base = (originalFileName as NSString).deletingPathExtension.lowercased()
        if let originalPath {
            let dir = (originalPath as NSString).deletingLastPathComponent
            return dir + "/" + base
        }
        return base
    }

    public init(id: String, type: AssetType = .image, fileExt: String = "", originalFileName: String = "",
                fileCreatedAt: Date? = nil, fileModifiedAt: Date? = nil,
                width: Int = 0, height: Int = 0, isFavorite: Bool = false, originalPath: String? = nil) {
        self.id = id
        self.type = type
        self.fileExt = fileExt
        self.originalFileName = originalFileName
        self.fileCreatedAt = fileCreatedAt
        self.fileModifiedAt = fileModifiedAt
        self.width = width
        self.height = height
        self.isFavorite = isFavorite
        self.originalPath = originalPath
    }

    /// The nested EXIF block on an asset detail (width/height live there in v4).
    private struct Exif: Decodable {
        var exifImageWidth: Int?
        var exifImageHeight: Int?
    }

    enum CodingKeys: String, CodingKey {
        case id, type, fileExt, originalFileName, fileName
        case fileCreatedAt, fileModifiedAt, width, height, isFavorite, originalPath
        case exif, exifInfo
    }

    /// Tolerant: the detail endpoint nests dimensions under `exif` and names the
    /// file `fileName`, while list endpoints carry `originalFileName` flat.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        type = (try? container.decode(AssetType.self, forKey: .type)) ?? .other
        let name = (try? container.decodeIfPresent(String.self, forKey: .originalFileName))
            ?? (try? container.decodeIfPresent(String.self, forKey: .fileName)) ?? ""
        originalFileName = name
        fileExt = (try? container.decodeIfPresent(String.self, forKey: .fileExt))
            ?? URL(fileURLWithPath: name).pathExtension
        fileCreatedAt = (try? container.decodeIfPresent(String.self, forKey: .fileCreatedAt)).flatMap(Self.date(from:))
        fileModifiedAt = (try? container.decodeIfPresent(String.self, forKey: .fileModifiedAt)).flatMap(Self.date(from:))
        let topWidth = (try? container.decodeIfPresent(Int.self, forKey: .width)) ?? 0
        let topHeight = (try? container.decodeIfPresent(Int.self, forKey: .height)) ?? 0
        if let exif = (try? container.decode(Exif.self, forKey: .exif)) ?? (try? container.decode(Exif.self, forKey: .exifInfo)),
           topWidth == 0 || topHeight == 0 {
            width = exif.exifImageWidth ?? topWidth
            height = exif.exifImageHeight ?? topHeight
        } else {
            width = topWidth
            height = topHeight
        }
        isFavorite = (try? container.decodeIfPresent(Bool.self, forKey: .isFavorite)) ?? false
        originalPath = try? container.decodeIfPresent(String.self, forKey: .originalPath)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(type.rawValue, forKey: .type)
        if !fileExt.isEmpty { try container.encode(fileExt, forKey: .fileExt) }
        try container.encode(originalFileName, forKey: .originalFileName)
        if let fileCreatedAt {
            try container.encode(ImmichClient.isoDateFormatter.string(from: fileCreatedAt), forKey: .fileCreatedAt)
        }
        if let fileModifiedAt {
            try container.encode(ImmichClient.isoDateFormatter.string(from: fileModifiedAt), forKey: .fileModifiedAt)
        }
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(isFavorite, forKey: .isFavorite)
        if let originalPath { try container.encode(originalPath, forKey: .originalPath) }
    }

    private static func date(from string: String?) -> Date? {
        ImmichClient.date(from: string)
    }
}

/// One user album.
public struct ImmichAlbum: Sendable, Hashable, Decodable {
    public var id: String
    public var name: String
    public var assetCount: Int

    public init(id: String, name: String, assetCount: Int = 0) {
        self.id = id
        self.name = name
        self.assetCount = assetCount
    }

    enum CodingKeys: String, CodingKey { case id, name, albumName, assetCount }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = (try? container.decode(String.self, forKey: .albumName))
            ?? (try? container.decode(String.self, forKey: .name)) ?? ""
        assetCount = (try? container.decodeIfPresent(Int.self, forKey: .assetCount)) ?? 0
    }
}

/// The scope of a timeline browse. Every scope is the same columnar timeline with a
/// query filter: no filter is the whole library, `isFavorite` the favorites, and
/// `albumId` one user album.
public enum TimelineFilter: Sendable, Hashable {
    case recents
    case favorites
    case album(id: String)

    /// The query params that narrow the timeline to this scope.
    var query: [String] {
        switch self {
        case .recents: []
        case .favorites: ["isFavorite=true"]
        case .album(let id): ["albumId=\(id)"]
        }
    }
}

public enum ImmichError: Error, LocalizedError, Sendable {
    case badBaseURL(String)
    case unauthorized
    case notFound(String)
    case server(status: Int, message: String)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .badBaseURL(let base): "That doesn't look like an Immich server: \(base)"
        case .unauthorized: "The Immich server rejected the API key."
        case .notFound(let what): "\(what) isn't on the server."
        case .server(let status, let message): "The Immich server returned an error (\(status))\(message.isEmpty ? "" : ": " + message)"
        case .transport(let reason): "Couldn't reach the Immich server (\(reason))."
        }
    }
}

/// The server's REST API (Immich v4, mounted at `/api`): browse the timeline, fetch
/// thumbnails/previews/originals, and upload rendered files.
///
/// The server authenticates with an API key in the `x-api-key` header.
public struct ImmichClient: Sendable {
    public let server: ImmichServer
    private let apiKey: String
    private let session: URLSession

    public init(server: ImmichServer, apiKey: String, session: URLSession = .shared) {
        self.server = server
        self.apiKey = apiKey
        self.session = session
    }

    /// ISO 8601 with milliseconds and a `Z` suffix, as the asset endpoints send it.
    static let isoDateFormatter: DateFormatter = Self.dateFormatter(format: "yyyy-MM-dd'T'HH:mm:ss.SSSZ")
    /// The timeline reports timestamps as UTC with no timezone suffix.
    static let timelineDateFormatter: DateFormatter = Self.dateFormatter(format: "yyyy-MM-dd'T'HH:mm:ss.SSS")

    private static func dateFormatter(format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter
    }

    /// Parses an Immich timestamp, which arrives with or without a timezone suffix.
    static func date(from string: String?) -> Date? {
        guard let string else { return nil }
        return isoDateFormatter.date(from: string) ?? timelineDateFormatter.date(from: string)
    }

    /// Whether the server is reachable. The ping endpoint answers without a key, so a
/// passing ping says nothing about the key — use `validateKey` for that.
    public func ping() async throws {
        _ = try await data(path: "/api/server/ping")
    }

    /// Confirms the API key is accepted. Hits an endpoint that requires it, so a bad
    /// key throws `.unauthorized` (the ping endpoint would pass either way).
    public func validateKey() async throws {
        _ = try await data(path: "/api/users/me")
    }

    /// The server's version, for the connection test (v4 reports it as components).
    public func version() async throws -> String {
        struct Version: Decodable { var major: Int; var minor: Int; var patch: Int }
        let data = try await data(path: "/api/server/version")
        if let version = try? JSONDecoder().decode(Version.self, from: data) {
            return "\(version.major).\(version.minor).\(version.patch)"
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (object?["version"] as? String) ?? "?"
    }

    public func albums() async throws -> [ImmichAlbum] {
        try await decode([ImmichAlbum].self, path: "/api/albums")
    }

    /// One asset's record: the full fields, including its original file name.
    public func asset(id: String) async throws -> ImmichAsset {
        try await decode(ImmichAsset.self, path: "/api/assets/\(id)")
    }

    /// The months of a timeline scope, newest first, for browsing.
    public func monthBuckets(filter: TimelineFilter = .recents, limit: Int = 24) async throws -> [(month: String, count: Int)] {
        struct Bucket: Decodable { var timeBucket: String; var count: Int }
        let path = "/api/timeline/buckets" + Self.query(["limit=\(limit)"] + filter.query)
        let data = try await data(path: path)
        return try JSONDecoder().decode([Bucket].self, from: data).map { ($0.timeBucket, $0.count) }
    }

    /// The assets in one timeline month of a scope, as light grid stubs (id, date,
    /// favorite, aspect). v4 returns these columnar: each field is an array aligned
    /// by index, so one request yields the whole month (no per-item round trips).
    public func assets(inMonth month: String, filter: TimelineFilter = .recents, limit: Int = 500) async throws -> [ImmichAsset] {
        struct Bucket: Decodable {
            var id: [String]
            var isFavorite: [Bool]?
            var ratio: [Double]?
            var createdAt: [String]?
        }
        let path = "/api/timeline/bucket" + Self.query(["timeBucket=\(month)", "limit=\(limit)"] + filter.query)
        let data = try await data(path: path)
        let bucket = try JSONDecoder().decode(Bucket.self, from: data)
        let (favorite, ratio, created) = (bucket.isFavorite, bucket.ratio, bucket.createdAt)
        return bucket.id.enumerated().compactMap { index, assetID in
            let isFavorite = index < (favorite?.count ?? 0) ? favorite?[index] ?? false : false
            let r = index < (ratio?.count ?? 0) ? ratio?[index] ?? 1 : 1
            let date = index < (created?.count ?? 0) ? Self.date(from: created?[index]) : nil
            return ImmichAsset(id: assetID, fileCreatedAt: date, width: Int((r * 1000).rounded()), height: 1000, isFavorite: isFavorite)
        }
    }

    /// Builds a query string from params, or an empty string for none.
    private static func query(_ params: [String]) -> String {
        let nonEmpty = params.filter { !$0.isEmpty }
        return nonEmpty.isEmpty ? "" : "?" + nonEmpty.joined(separator: "&")
    }

    /// One page of assets in a scope, with full metadata (file name, width/height,
    /// type) so the grid can group RAW+JPEG pairs and show kind badges without a
    /// per-tile detail request. `nextPage` is nil on the last page.
    public func searchAssets(
        page: Int = 1,
        size: Int = 250,
        filter: TimelineFilter = .recents
    ) async throws -> (items: [ImmichAsset], nextPage: Int?) {
        var body: [String: Any] = ["page": page, "size": size, "order": "desc", "sortBy": "fileCreatedAt"]
        switch filter {
        case .recents: break
        case .favorites: body["isFavorite"] = true
        case .album(let id): body["albumIds"] = [id]
        }
        let data = try await postData(path: "/api/search/metadata", body: body)
        struct Response: Decodable {
            struct Assets: Decodable { var items: [ImmichAsset]; var nextPage: String? }
            var assets: Assets
        }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return (decoded.assets.items, decoded.assets.nextPage.flatMap(Int.init))
    }

    /// The small thumbnail for a grid tile.
    public func thumbnail(id: String) async throws -> Data {
        try await data(path: "/api/assets/\(id)/thumbnail")
    }

    /// The medium preview: bigger than the thumbnail, small enough to fetch per tile.
    /// Absent (404) for assets Immich didn't transcode.
    public func preview(id: String) async throws -> Data {
        try await data(path: "/api/assets/\(id)/preview")
    }

    /// The original file into `destination`. For a RAW+JPEG pair the RAW is the
    /// asset's original; when there is no pair the uploaded file is.
    public func original(id: String, into destination: URL) async throws {
        do {
            try await download(path: "/api/assets/\(id)/original", into: destination)
        } catch let error as ImmichError {
            // A 404 on /original/ means there is no original at that path: try the pair path.
            if case .notFound = error {
                try await download(path: "/api/assets/\(id)/originals", into: destination)
            } else {
                throw error
            }
        }
    }

    /// Uploads a rendered file as a new asset. Returns the new asset's id.
    @discardableResult
    public func upload(file: URL, dateTime: Date? = nil) async throws -> String {
        let boundary = "lighteditor-\(UUID().uuidString)"
        var body = Data()
        func textPart(_ name: String, value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        let stamp = Self.isoDateFormatter.string(from: dateTime ?? Date())
        textPart("fileCreatedAt", value: stamp)
        textPart("fileModifiedAt", value: stamp)
        textPart("isFavorite", value: "false")
        let contents = try Data(contentsOf: file)
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"assetData\"; filename=\"\(file.lastPathComponent)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8))
        body.append(contents)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = try request(path: "/api/assets")
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await send(request)
        try Self.check(response, body: data)
        struct Result: Decodable { var id: String }
        return try JSONDecoder().decode(Result.self, from: data).id
    }

    // MARK: Batch management — delete, favorite, album

    /// Soft-delete assets: moves them to trash. A deleted asset can be restored
    /// via `/api/trash/restore`.
    public func delete(ids: [String]) async throws {
        try await deleteBody("/api/assets", body: ["ids": ids])
    }

    /// Restores assets from trash.
    public func restore(ids: [String]) async throws {
        _ = try await postData(path: "/api/trash/restore/assets", body: ["ids": ids])
    }

    /// Sets favorite status for a set of assets.
    public func toggleFavorite(ids: [String], isFavorite: Bool) async throws {
        try await put("/api/assets", body: ["ids": ids, "isFavorite": isFavorite])
    }

    /// Adds assets to one or more albums.
    public func addToAlbum(albumIds: [String], assetIds: [String]) async throws {
        try await put("/api/albums/assets", body: ["albumIds": albumIds, "assetIds": assetIds])
    }

    /// Removes assets from an album.
    public func removeFromAlbum(albumId: String, assetIds: [String]) async throws {
        try await deleteBody("/api/albums/\(albumId)/assets", body: ["ids": assetIds])
    }

    // MARK: Transport

    private func data(path: String) async throws -> Data {
        let (body, response) = try await send(request(path: path))
        try Self.check(response, body: body)
        return body
    }

    private func postData(path: String, body: [String: Any]) async throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: body)
        var request = try request(path: path)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (respBody, response) = try await send(request)
        try Self.check(response, body: respBody)
        return respBody
    }

    private func put(_ path: String, body: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: body)
        var request = try request(path: path)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (respBody, response) = try await send(request)
        try Self.check(response, body: respBody)
    }

    private func deleteBody(_ path: String, body: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: body)
        var request = try request(path: path)
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (respBody, response) = try await send(request)
        try Self.check(response, body: respBody)
    }

    private func decode<T: Decodable>(_ type: T.Type, path: String) async throws -> T {
        let (body, response) = try await send(request(path: path))
        try Self.check(response, body: body)
        return try JSONDecoder().decode(T.self, from: body)
    }

    private func download(path: String, into destination: URL) async throws {
        let (data, response) = try await send(request(path: path))
        try Self.check(response, body: data)
        try data.write(to: destination, options: .atomic)
    }

    private func request(path: String) throws -> URLRequest {
        guard let url = Self.url(for: path, on: server.baseURL) else {
            throw ImmichError.badBaseURL(server.baseURL.absoluteString)
        }
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ImmichError.transport(error.localizedDescription)
        }
    }

    /// Joins the base URL and a path, letting `?query` in the path become the query.
    private static func url(for path: String, on base: URL) -> URL? {
        var baseString = base.absoluteString
        if baseString.hasSuffix("/") { baseString.removeLast() }
        let joined = baseString + (path.hasPrefix("/") ? path : "/\(path)")
        return URL(string: joined)
    }

    private static func check(_ response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200...299: return
        case 401, 403: throw ImmichError.unauthorized
        case 404: throw ImmichError.notFound("the requested resource")
        default:
            let detail = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["message"] as? String
                ?? String(data: body.prefix(160), encoding: .utf8) ?? ""
            throw ImmichError.server(status: http.statusCode, message: detail)
        }
    }
}