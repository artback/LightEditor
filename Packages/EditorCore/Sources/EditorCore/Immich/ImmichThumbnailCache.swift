import CoreGraphics
import Foundation

/// Two-level cache for Immich grid images: decoded `CGImage`s in memory and the
/// server's thumbnail/preview bytes on disk, so scrolling and filter switches
/// don't refetch or re-decode.
final class ImmichThumbnailCache: @unchecked Sendable {
    private final class ImageBox {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let directory: URL
    private let images = NSCache<NSString, ImageBox>()
    private let maxDiskBytes = 400 * 1024 * 1024

    init(serverID: String) {
        let base = URL.cachesDirectory.appending(path: "ImmichThumbnails/\(serverID)", directoryHint: .isDirectory)
        directory = base
        images.countLimit = 600
        images.totalCostLimit = 150 * 1024 * 1024
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        Task.detached(priority: .utility) { [weak self] in self?.trimIfNeeded() }
    }

    func image(forKey key: String) -> CGImage? {
        images.object(forKey: key as NSString)?.image
    }

    func storeImage(_ image: CGImage, forKey key: String) {
        let cost = image.bytesPerRow * image.height
        images.setObject(ImageBox(image), forKey: key as NSString, cost: cost)
    }

    func data(assetID: String, variant: String) -> Data? {
        try? Data(contentsOf: file(assetID: assetID, variant: variant))
    }

    func store(_ data: Data, assetID: String, variant: String) {
        try? data.write(to: file(assetID: assetID, variant: variant), options: .atomic)
    }

    func remove(assetID: String) {
        for variant in ["thumb", "preview"] {
            try? FileManager.default.removeItem(at: file(assetID: assetID, variant: variant))
        }
    }

    private func file(assetID: String, variant: String) -> URL {
        directory.appending(path: "\(assetID)-\(variant)")
    }

    private func trimIfNeeded() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: []
        ) else { return }
        var entries: [(url: URL, size: Int, date: Date)] = []
        var total = 0
        for file in files {
            guard let values = try? file.resourceValues(forKeys: keys), let size = values.fileSize else { continue }
            entries.append((file, size, values.contentModificationDate ?? .distantPast))
            total += size
        }
        guard total > maxDiskBytes else { return }
        entries.sort { $0.date < $1.date }
        let target = maxDiskBytes / 5 * 4
        var remaining = total
        for entry in entries {
            guard remaining > target else { break }
            try? FileManager.default.removeItem(at: entry.url)
            remaining -= entry.size
        }
    }
}