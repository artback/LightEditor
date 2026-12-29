import EditorCore
import SwiftUI

/// Presents the Add Immich Server sheet whenever `addImmichServerRequested` is set.
extension View {
    func immichAddServerSheet(app: AppModel) -> some View {
        sheet(isPresented: Binding(
            get: { app.addImmichServerRequested },
            set: { app.addImmichServerRequested = $0 }
        )) {
            AddImmichServerSheet(app: app)
        }
    }
}

/// Photomator-style quick filter chips above the Immich grid.
struct ImmichFilterChips: View {
    let app: AppModel

    var body: some View {
        if app.immichLibrary != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ImmichFilter.allCases, id: \.self) { filter in
                        let selected = app.immichFilter == filter
                        Button {
                            app.setImmichFilter(selected && filter != .all ? .all : filter)
                        } label: {
                            Label(filter.title, systemImage: filter.systemImage)
                                .font(.footnote.weight(.semibold))
                                .padding(.horizontal, 13).padding(.vertical, 7)
                                .background(selected ? Theme.accent : Theme.panelRaised.opacity(0.8), in: Capsule())
                                .foregroundStyle(selected ? Theme.onAccent : Theme.textPrimary)
                                .overlay(Capsule().strokeBorder(selected ? Color.clear : Theme.divider))
                                .shadow(color: selected ? Theme.accent.opacity(0.35) : .clear, radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("library.filter.\(filter.rawValue)")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .animation(.snappy(duration: 0.2), value: app.immichFilter)
            }
        }
    }
}

/// Immich photo management in the library's selection bar: Favorite, Move to
/// Album and Delete, shown only while an Immich server is the library.
struct ImmichSelectionActions: View {
    let app: AppModel
    let selection: Set<String>
    let endSelection: () -> Void
    @State private var showingAlbumPicker = false
    @State private var confirmingDelete = false

    private var allFavorite: Bool {
        guard !selection.isEmpty else { return false }
        let assets = app.assets
        return selection.allSatisfy { id in
            guard let index = assets.index(of: id) else { return false }
            return assets[index].isFavorite
        }
    }

    var body: some View {
        if app.immichLibrary != nil {
            Button(allFavorite ? "Unfavorite" : "Favorite", systemImage: allFavorite ? "heart.slash" : "heart") {
                app.setFavorite(ids: Array(selection), count: selection.count, isFavorite: !allFavorite)
                endSelection()
            }
            .disabled(selection.isEmpty)
            .accessibilityIdentifier("library.favorite")
            Button("Move to Album", systemImage: "rectangle.stack") { showingAlbumPicker = true }
                .disabled(selection.isEmpty)
                .accessibilityIdentifier("library.album")
            Button("Delete", systemImage: "trash") { confirmingDelete = true }
                .themedDestructive()
                .disabled(selection.isEmpty)
                .accessibilityIdentifier("library.delete")
                .confirmationDialog(
                    "Move \(selection.count) photo\(selection.count == 1 ? "" : "s") to Trash?",
                    isPresented: $confirmingDelete,
                    titleVisibility: .visible
                ) {
                    Button(selection.count == 1 ? "Delete Photo" : "Delete \(selection.count) Photos", role: .destructive) {
                        app.deletePhotos(ids: Array(selection), count: selection.count)
                        endSelection()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The photos go to the Immich trash and can be restored.")
                }
                .sheet(isPresented: $showingAlbumPicker) {
                    AlbumPickerSheet(app: app, assetIDs: Array(selection))
                }
        }
    }
}

/// A small pill on each Immich tile: "RAW", "JPG", "HEIC", "VIDEO", plus a heart
/// when the photo is a favorite.
struct ImmichTileOverlay: View {
    let app: AppModel
    let asset: PhotoAsset

    var body: some View {
        if app.immichLibrary != nil {
            HStack(alignment: .top) {
                if let label = app.immichLibrary?.kindLabel(for: asset.id), !label.isEmpty {
                    Text(label)
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                }
                Spacer()
                if asset.isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(4)
                        .background(.black.opacity(0.45), in: Circle())
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
        }
    }
}

/// Photomator-style caption under each Immich tile: file name and pixel size.
struct ImmichTileCaption: View {
    let app: AppModel
    let asset: PhotoAsset

    var body: some View {
        if app.immichLibrary != nil {
            VStack(spacing: 1) {
                Text(displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                if asset.pixelWidth > 0, asset.pixelHeight > 0 {
                    Text("\(asset.pixelWidth) × \(asset.pixelHeight)")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var displayName: String {
        guard let name = app.immichLibrary?.originalFileName(for: asset.id), !name.isEmpty else { return "" }
        return (name as NSString).deletingPathExtension
    }
}

/// Context-menu entries choosing RAW or JPG for a RAW+JPEG pair (RAW opens by
/// default when the tile is clicked).
struct ImmichContextMenu: View {
    let app: AppModel
    let asset: PhotoAsset
    let open: (PhotoAsset) -> Void

    var body: some View {
        if let library = app.immichLibrary {
            let variants = library.variants(for: asset.id)
            if variants.count > 1 {
                Divider()
                ForEach(variants) { variant in
                    Button(variant.label) { open(variant.asset) }
                }
            }
        }
    }
}

/// "Moved to trash · Undo" banner shown after deleting Immich photos.
struct ImmichUndoBanner: View {
    let app: AppModel

    var body: some View {
        if let batch = app.immich.lastDeleted {
            HStack(spacing: 12) {
                Text(batch.count == 1 ? "Photo moved to trash" : "\(batch.count) photos moved to trash")
                    .font(.subheadline.weight(.medium))
                Button("Undo") { Task { await app.undoImmichDelete() } }
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("immich.undoDelete")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Theme.panelRaised, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.divider))
            .foregroundStyle(Theme.textPrimary)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityIdentifier("immich.undoBanner")
        }
    }
}

/// Picks an Immich album to move selected photos into.
struct AlbumPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var albums: [ImmichAlbum] = []
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var selectedAlbum: String?
    let app: AppModel
    let assetIDs: [String]

    var body: some View {
        NavigationStack {
            Form {
                if loading {
                    Section { ProgressView("Loading albums…") }
                } else if let errorMessage {
                    Section { Text(errorMessage).themedDestructive() }
                } else if albums.isEmpty {
                    Section { Text("No albums yet") }
                } else {
                    Picker("Album", selection: $selectedAlbum) {
                        ForEach(albums, id: \.id) { album in
                            Text(album.name).tag(album.id as String?)
                        }
                    }
                }
            }
            .themedSheetList()
            .navigationTitle("Move to Album")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move") {
                        if let albumId = selectedAlbum {
                            let title = albums.first(where: { $0.id == albumId })?.name ?? "Album"
                            app.moveToAlbum(ids: assetIDs, albumId: albumId, albumTitle: title, count: assetIDs.count)
                        }
                        dismiss()
                    }
                    .disabled(selectedAlbum == nil)
                }
            }
            .task { await loadAlbums() }
        }
        .frame(minWidth: 420, minHeight: 400)
    }

    private func loadAlbums() async {
        guard let immich = app.immichLibrary else {
            errorMessage = "Not connected to an Immich server"
            loading = false
            return
        }
        do {
            albums = try await immich.albums()
            loading = false
        } catch {
            errorMessage = error.localizedDescription
            loading = false
        }
    }
}

/// Immich servers in the first-run access screen.
struct ImmichAccessChoices: View {
    let app: AppModel

    var body: some View {
        ForEach(app.immichServers) { server in
            Button("Open “\(server.name)” (Immich)", systemImage: "server.rack") { app.openImmich(server) }
        }
        Button("Add Immich Server…", systemImage: "server.rack") { app.addImmichServerRequested = true }
            .accessibilityIdentifier("access.addImmich")
    }
}

/// Immich servers in the Albums menu / Mac sidebar `LibraryChoices`.
struct ImmichLibraryChoices: View {
    let app: AppModel

    var body: some View {
        ForEach(app.immichServers) { server in
            Button {
                if app.currentImmichServerID != server.id { app.openImmich(server) }
            } label: {
                Label(server.name, systemImage: app.currentImmichServerID == server.id ? "checkmark" : "server.rack")
            }
            .contextMenu {
                Button("Remove Server", systemImage: "server.rack", role: .destructive) { app.removeImmich(server) }
            }
            .accessibilityIdentifier("library.immich.\(server.name)")
        }
        Button("Add Immich Server…", systemImage: "server.rack") { app.addImmichServerRequested = true }
            .accessibilityIdentifier("library.addImmich")
    }
}

/// Bulk export option: upload rendered copies to the Immich server.
struct ImmichBulkExportButton: View {
    let app: AppModel
    let assets: [PhotoAsset]
    let options: ExportOptions
    let finish: () -> Void

    var body: some View {
        if let immich = app.immichLibrary {
            let noun = assets.count == 1 ? "1 Photo" : "\(assets.count) Photos"
            Button("Save \(noun) to \(immich.server.name) (Immich)", systemImage: "icloud.and.arrow.up") {
                app.export(assets, options: options, to: .immich)
                finish()
            }
            .accessibilityIdentifier("bulkExport.immich")
        }
    }
}

/// Export-sheet option: render this single photo and upload it to Immich.
struct ImmichExportButton: View {
    let model: EditorModel
    let options: ExportOptions
    @State private var uploading = false
    @State private var errorMessage: String?

    var body: some View {
        if let immich = model.app.immichLibrary {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    Task { await upload(to: immich) }
                } label: {
                    HStack {
                        Label(
                            uploading ? "Uploading to \(immich.displayName)…" : "Upload to \(immich.displayName)",
                            systemImage: "square.and.arrow.up"
                        )
                        Spacer()
                        if uploading { ProgressView() }
                    }
                }
                .disabled(uploading)
                .accessibilityIdentifier("export.immich")
                if let errorMessage {
                    Text(errorMessage).themedDestructive()
                }
            }
        }
    }

    private func upload(to immich: ImmichLibrary) async {
        uploading = true
        errorMessage = nil
        guard let task = model.export(options) else { uploading = false; return }
        do {
            let url = try await task.value
            try await immich.upload(file: url)
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
        uploading = false
    }
}