import Foundation
import Synchronization
import Testing
@testable import EditorCore

/// A canned-response server for the Immich client's paths, keyed by request URL.
struct CannedResponse {
    let status: Int
    let body: Data
}

final class StubServer: URLProtocol, @unchecked Sendable {
    static let responses = Mutex<[URL: CannedResponse]>([:])

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "immich.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let entry = Self.responses.withLock({ $0[url] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: entry.status, httpVersion: "1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: entry.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return URLSession(configuration: configuration)
    }
}

/// Builds the same URL the client does (base + path, with any `?query` intact).
private func stub(_ path: String, status: Int = 200, body: String) {
    let joined = "https://immich.test/" + (path.hasPrefix("/") ? String(path.dropFirst()) : path)
    let url = URL(string: joined)!
    StubServer.responses.withLock { $0[url] = CannedResponse(status: status, body: Data(body.utf8)) }
}

private let testServer = ImmichServer(name: "test", baseURL: URL(string: "https://immich.test")!)

@Suite struct ImmichClientTests {
    @Test func assetsInMonthDecodeColumnar() async throws {
        stub("api/timeline/bucket?timeBucket=2026-12&limit=100", body: """
        {"id":["a","b"],"isFavorite":[true,false],"ratio":[1.5,2.0]}
        """)
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        let assets = try await client.assets(inMonth: "2026-12", limit: 100)
        #expect(assets.count == 2)
        #expect(assets[0].id == "a")
        #expect(assets[1].id == "b")
        #expect(assets[0].isFavorite)
        #expect(!assets[1].isFavorite)
        #expect(assets[0].width == 1500)
        #expect(assets[0].height == 1000)
    }

    @Test func albumsDecode() async throws {
        stub("api/albums", body: """
        [{"id":"x","albumName":"Trip","assetCount":5},{"id":"y","albumName":"Family","assetCount":0}]
        """)
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        let albums = try await client.albums()
        #expect(albums.map(\.name) == ["Trip", "Family"])
        #expect(albums[0].assetCount == 5)
    }

    @Test func versionParsesComponents() async throws {
        stub("api/server/version", body: """
        {"major":4,"minor":0,"patch":1,"featureLevel":5}
        """)
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        #expect(try await client.version() == "4.0.1")
    }

    @Test func originalFallsBackToOriginals() async throws {
        stub("api/assets/abc/original", status: 404, body: "{}")
        stub("api/assets/abc/originals", body: "RAWBYTES")
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        let destination = FileManager.default.temporaryDirectory.appending(path: "immich-test-\(UUID().uuidString).arw")
        defer { try? FileManager.default.removeItem(at: destination) }
        try await client.original(id: "abc", into: destination)
        #expect(try Data(contentsOf: destination) == Data("RAWBYTES".utf8))
    }

    @Test func badKeyIsUnauthorized() async throws {
        stub("api/server/ping", status: 401, body: """
        {"message":"Unauthorized"}
        """)
        let client = ImmichClient(server: testServer, apiKey: "wrong", session: StubServer.session())
        var threw = false
        do {
            _ = try await client.ping()
        } catch let error as ImmichError {
            threw = true
            if case .unauthorized = error {
                #expect(true)
            } else {
                #expect(false, "expected unauthorized, got \(error)")
            }
        }
        #expect(threw, "ping should throw unauthorized for a bad key")
    }

    @Test func albumFilterBuildsQuery() async throws {
        stub("api/timeline/buckets?limit=24&albumId=ALB", body: """
        [{"timeBucket":"2026-12-01","count":86}]
        """)
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        let months = try await client.monthBuckets(filter: .album(id: "ALB"))
        #expect(months.count == 1)
        #expect(months[0].month == "2026-12-01")
        #expect(months[0].count == 86)
    }

    @Test func favoritesFilterBuildsQuery() async throws {
        stub("api/timeline/bucket?timeBucket=2026-12-01&limit=500&isFavorite=true", body: """
        {"id":["f1","f2"],"isFavorite":[true,true]}
        """)
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        let assets = try await client.assets(inMonth: "2026-12-01", filter: .favorites, limit: 500)
        #expect(assets.map { $0.id } == ["f1", "f2"])
        #expect(assets.allSatisfy { $0.isFavorite })
    }

    @Test func timelineDateParsesSuffixless() async throws {
        stub("api/timeline/bucket?timeBucket=2026-12-01&limit=500", body: """
        {"id":["a"],"createdAt":["2026-12-01T10:30:00.000"]}
        """)
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        let assets = try await client.assets(inMonth: "2026-12-01", limit: 500)
        #expect(assets[0].fileCreatedAt != nil)
    }

    @Test func searchAssetsDecodesMetadataAndPaging() async throws {
        stub("api/search/metadata", body: """
        {"assets":{"count":2,"nextPage":"2","items":[
          {"id":"raw1","type":"IMAGE","originalFileName":"L1030164.DNG","originalPath":"/tank/photos/2026-12-26/L1030164.DNG","width":6024,"height":4048,"isFavorite":false,"fileCreatedAt":"2026-12-26T15:00:00.000Z"},
          {"id":"jpg1","type":"IMAGE","originalFileName":"L1030164.JPG","originalPath":"/tank/photos/2026-12-26/L1030164.JPG","width":6000,"height":4000,"isFavorite":true,"fileCreatedAt":"2026-12-26T15:00:00.000Z"}
        ]}}
        """)
        let client = ImmichClient(server: testServer, apiKey: "key", session: StubServer.session())
        let page = try await client.searchAssets(page: 1, size: 250)
        #expect(page.items.count == 2)
        #expect(page.nextPage == 2)
        #expect(page.items[0].fileExt == "DNG")
        #expect(page.items[0].width == 6024)
        #expect(page.items[0].isRAW)
        #expect(page.items[1].kindLabel == "JPG")
        #expect(page.items[0].pairingKey == page.items[1].pairingKey)
    }

    @Test func rawJpgPairsShareKeyAndLabel() {
        let raw = ImmichAsset(id: "r", fileExt: "DNG", originalFileName: "L1030164.DNG", originalPath: "/p/2026-12-26/L1030164.DNG")
        let jpg = ImmichAsset(id: "j", fileExt: "JPG", originalFileName: "L1030164.JPG", originalPath: "/p/2026-12-26/L1030164.JPG")
        #expect(raw.isRAW)
        #expect(raw.kindLabel == "RAW")
        #expect(!jpg.isRAW)
        #expect(jpg.kindLabel == "JPG")
        #expect(raw.pairingKey == jpg.pairingKey)
        let video = ImmichAsset(id: "v", type: .video, fileExt: "MP4", originalFileName: "clip.mp4")
        #expect(video.kindLabel == "VIDEO")
    }
}

@Suite struct ImmichEditStoreTests {
    @Test func roundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "ImmichEdits-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ImmichEditStore(server: testServer, directory: directory)
        let recipe = Recipe()
        try store.save(recipe: recipe, rendered: Data([1, 2, 3]), for: "asset-1")
        #expect(store.editedIDs().contains("asset-1"))
        if case .ours(let loaded) = store.storedEdit(for: "asset-1") {
            #expect(loaded.params == recipe.params)
        } else {
            #expect(false, "stored edit should be ours")
        }
        #expect(store.renderedData(for: "asset-1") == Data([1, 2, 3]))
        #expect(store.renderedBytes(for: "asset-1") == 3)
        store.remove("asset-1")
        if case .none = store.storedEdit(for: "asset-1") {
            #expect(true)
        } else {
            #expect(false, "reverted edit should be none")
        }
    }
}