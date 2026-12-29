import Foundation

/// LightEditor's edits for one Immich server's photos, kept on this device.
///
/// The server has no notion of a LightEditor recipe, so each edit lives here, the
/// way `FolderLibrary` keeps a `.raweditor` sidecar next to each file: the recipe as
/// JSON and the rendered result, keyed by the asset's ID. The server's original is
/// never touched.
public struct ImmichEditStore: Sendable {
    private let directory: URL

    public init(server: ImmichServer, directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directory = support.appending(path: "ImmichEdits/\(server.id)", directoryHint: .isDirectory)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    private func recipeURL(_ assetID: String) -> URL { directory.appending(path: "\(assetID).recipe.json") }
    private func renderedURL(_ assetID: String) -> URL { directory.appending(path: "\(assetID).rendered") }

    /// The IDs with a stored edit, read once from the directory for a whole album.
    public func editedIDs() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names.filter { $0.hasSuffix(".recipe.json") }.map { String($0.dropLast(".recipe.json".count)) })
    }

    public func storedEdit(for assetID: String) -> StoredEdit {
        guard let data = try? Data(contentsOf: recipeURL(assetID)) else { return .none }
        return StoredEdit.decodeRecipeData(data)
    }

    public func save(recipe: Recipe, rendered: Data, for assetID: String) throws {
        try RecipeCodec.encode(recipe).write(to: recipeURL(assetID), options: .atomic)
        try rendered.write(to: renderedURL(assetID), options: .atomic)
    }

    public func renderedData(for assetID: String) -> Data? {
        try? Data(contentsOf: renderedURL(assetID))
    }

    public func renderedBytes(for assetID: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: renderedURL(assetID).path))?[.size] as? Int
    }

    public func remove(_ assetID: String) {
        try? FileManager.default.removeItem(at: recipeURL(assetID))
        try? FileManager.default.removeItem(at: renderedURL(assetID))
    }
}