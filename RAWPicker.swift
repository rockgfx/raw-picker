// RAW Picker v0.1.0
// Lightweight RAW photo culling for macOS.
// Browse fast with embedded previews, select with Space, export the picks.

import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Models

enum PhotoStatus: String, Codable {
    case none
    case selected
    case rejected
}

enum PhotoFilter: String, CaseIterable, Codable {
    case all = "All"
    case selected = "Selected"
    case unselected = "Unselected"
    case rejected = "Rejected"
}

struct Photo: Identifiable, Hashable {
    let id: String          // path relative to the opened folder
    let url: URL            // primary file (RAW when present, otherwise JPG/HEIC/TIF)
    let sidecars: [URL]     // same-name JPG / XMP files exported together with the RAW
    var name: String { url.lastPathComponent }
}

struct Session: Codable {
    var folderPath: String
    var includeSubfolders: Bool
    var statuses: [String: String]
    var currentID: String?
    var filter: String
}

// MARK: - Image loading (embedded previews first, full decode only for zoom)

final class ImageLoader {
    static let shared = ImageLoader()

    private let previewCache = NSCache<NSString, NSImage>()
    private let thumbCache = NSCache<NSString, NSImage>()

    private init() {
        previewCache.countLimit = 24
        thumbCache.countLimit = 600
    }

    private func cacheKey(_ url: URL, _ maxPixel: Int) -> NSString {
        "\(url.path)|\(maxPixel)" as NSString
    }

    /// Synchronous decode. Call from a background queue only.
    /// With `always == false` ImageIO uses the preview embedded in the RAW file
    /// when one exists, which is what makes browsing fast and light.
    /// With `always == true` it decodes the full image (used only for 100% zoom).
    private func makeImage(url: URL, maxPixel: Int, always: Bool) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        if always {
            options[kCGImageSourceCreateThumbnailFromImageAlways] = true
        } else {
            options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
        }
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage,
                       size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    func image(url: URL, maxPixel: Int, always: Bool = false) async -> NSImage? {
        let cache = maxPixel <= 400 ? thumbCache : previewCache
        let key = cacheKey(url, maxPixel)
        if let cached = cache.object(forKey: key) { return cached }
        let loaded = await Task.detached(priority: .userInitiated) { [self] in
            makeImage(url: url, maxPixel: maxPixel, always: always)
        }.value
        if let loaded = loaded, !always {
            cache.setObject(loaded, forKey: key)
        }
        return loaded
    }

    func prefetch(urls: [URL], maxPixel: Int) {
        let missing = urls.filter { previewCache.object(forKey: cacheKey($0, maxPixel)) == nil }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .utility) { [self] in
            for url in missing {
                if let image = makeImage(url: url, maxPixel: maxPixel, always: false) {
                    previewCache.setObject(image, forKey: cacheKey(url, maxPixel))
                }
            }
        }
    }
}

// MARK: - App state

@MainActor
final class AppState: ObservableObject {
    @Published var folderURL: URL?
    @Published var photos: [Photo] = []
    @Published var statuses: [String: PhotoStatus] = [:]
    @Published var currentID: String?
    @Published var isZoomed = false
    @Published var isExporting = false
    @Published var isScanning = false
    @Published var statusMessage = "Open a folder to start culling."
    @Published var lastExportURL: URL?

    @Published var filter: PhotoFilter = .all {
        didSet {
            guard !isRestoring else { return }
            ensureCurrentVisible()
            saveSession()
        }
    }
    @Published var includeSubfolders = false {
        didSet {
            guard !isRestoring, let folder = folderURL else { return }
            scan(folder: folder, restoring: false)
        }
    }

    private var isRestoring = false

    nonisolated static let rawExtensions: Set<String> = [
        "arw", "cr2", "cr3", "nef", "nrw", "dng", "raf", "orf", "rw2",
        "pef", "srw", "x3f", "iiq", "3fr", "fff", "erf", "kdc", "mrw",
        "mos", "raw", "rwl"
    ]
    nonisolated static let imageExtensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "tif", "tiff", "png"]

    var visiblePhotos: [Photo] {
        switch filter {
        case .all: return photos
        case .selected: return photos.filter { status(of: $0) == .selected }
        case .unselected: return photos.filter { status(of: $0) == .none }
        case .rejected: return photos.filter { status(of: $0) == .rejected }
        }
    }

    var currentPhoto: Photo? {
        guard let currentID = currentID else { return visiblePhotos.first }
        return photos.first { $0.id == currentID } ?? visiblePhotos.first
    }

    var currentVisibleIndex: Int? {
        guard let current = currentPhoto else { return nil }
        return visiblePhotos.firstIndex { $0.id == current.id }
    }

    var selectedCount: Int { photos.filter { status(of: $0) == .selected }.count }
    var rejectedCount: Int { photos.filter { status(of: $0) == .rejected }.count }

    func status(of photo: Photo) -> PhotoStatus {
        statuses[photo.id] ?? .none
    }

    // MARK: Opening and scanning

    func openFolderPanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Photo Folder"
        panel.prompt = "Open"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if let folderURL = folderURL {
            panel.directoryURL = folderURL.deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url {
            openFolder(url)
        }
    }

    func openFolder(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
        let folder = isDirectory.boolValue ? url : url.deletingLastPathComponent()
        folderURL = folder
        lastExportURL = nil
        scan(folder: folder, restoring: false)
    }

    private func scan(folder: URL, restoring: Bool) {
        isScanning = true
        statusMessage = "Scanning \(folder.lastPathComponent)…"
        let includeSub = includeSubfolders
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                Self.collectPhotos(folder: folder, includeSubfolders: includeSub)
            }.value
            photos = found
            if !restoring {
                // Keep marks for files that still exist, drop the rest.
                let ids = Set(found.map { $0.id })
                statuses = statuses.filter { ids.contains($0.key) }
                if currentID == nil || !ids.contains(currentID ?? "") {
                    currentID = found.first?.id
                }
            }
            isZoomed = false
            isScanning = false
            if found.isEmpty {
                statusMessage = "No RAW or JPG photos found in \(folder.lastPathComponent)."
            } else {
                statusMessage = "\(found.count) photos in \(folder.lastPathComponent) · \(selectedCount) selected"
            }
            ensureCurrentVisible()
            saveSession()
        }
    }

    nonisolated private static func collectPhotos(folder: URL, includeSubfolders: Bool) -> [Photo] {
        let fm = FileManager.default
        var files: [URL] = []
        if includeSubfolders {
            if let enumerator = fm.enumerator(at: folder,
                                              includingPropertiesForKeys: [.isRegularFileKey],
                                              options: [.skipsHiddenFiles]) {
                for case let file as URL in enumerator {
                    // Never re-import our own export folder.
                    let relative = relativePath(of: file, in: folder)
                    if relative == "Selected" || relative.hasPrefix("Selected/") { continue }
                    files.append(file)
                }
            }
        } else {
            files = (try? fm.contentsOfDirectory(at: folder,
                                                 includingPropertiesForKeys: [.isRegularFileKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        }

        // Group files that share a base name: RAW is primary, JPG/XMP ride along.
        var groups: [String: [URL]] = [:]
        for file in files {
            let ext = file.pathExtension.lowercased()
            guard rawExtensions.contains(ext) || imageExtensions.contains(ext) || ext == "xmp" else { continue }
            let dir = file.deletingLastPathComponent().path
            let base = file.deletingPathExtension().lastPathComponent.lowercased()
            groups["\(dir)|\(base)", default: []].append(file)
        }

        var result: [Photo] = []
        for (_, group) in groups {
            let raws = group.filter { rawExtensions.contains($0.pathExtension.lowercased()) }
            let images = group.filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            guard let primary = raws.sorted(by: { $0.path < $1.path }).first
                    ?? images.sorted(by: { $0.path < $1.path }).first else { continue }
            let sidecars = group.filter { $0 != primary }
                .sorted(by: { $0.path < $1.path })
            result.append(Photo(id: relativePath(of: primary, in: folder),
                                url: primary,
                                sidecars: sidecars))
        }
        result.sort {
            $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
        return result
    }

    nonisolated private static func relativePath(of file: URL, in folder: URL) -> String {
        let folderPath = folder.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        if filePath.hasPrefix(folderPath + "/") {
            return String(filePath.dropFirst(folderPath.count + 1))
        }
        return file.lastPathComponent
    }

    // MARK: Navigation and marking

    func setCurrent(_ photo: Photo) {
        currentID = photo.id
        isZoomed = false
        saveSession()
    }

    private func ensureCurrentVisible() {
        let visible = visiblePhotos
        guard !visible.isEmpty else { return }
        if let currentID = currentID, visible.contains(where: { $0.id == currentID }) {
            return
        }
        currentID = visible.first?.id
        isZoomed = false
    }

    func move(by offset: Int) {
        let visible = visiblePhotos
        guard !visible.isEmpty else { return }
        let index = currentVisibleIndex ?? 0
        let next = min(max(index + offset, 0), visible.count - 1)
        setCurrent(visible[next])
    }

    func moveToStart() {
        if let first = visiblePhotos.first { setCurrent(first) }
    }

    func moveToEnd() {
        if let last = visiblePhotos.last { setCurrent(last) }
    }

    func cycleFilter() {
        let all = PhotoFilter.allCases
        if let index = all.firstIndex(of: filter) {
            filter = all[(index + 1) % all.count]
        }
    }

    /// Toggle a mark on the current photo, then advance so culling stays one-handed.
    private func toggle(_ mark: PhotoStatus) {
        guard let photo = currentPhoto else { return }
        let visibleBefore = visiblePhotos
        let indexBefore = visibleBefore.firstIndex { $0.id == photo.id } ?? 0

        if status(of: photo) == mark {
            statuses[photo.id] = PhotoStatus.none
        } else {
            statuses[photo.id] = mark
        }
        statusMessage = "\(selectedCount) selected · \(rejectedCount) rejected · \(photos.count) total"

        let visibleAfter = visiblePhotos
        if visibleAfter.isEmpty {
            currentID = nil
            isZoomed = false
        } else if let newIndex = visibleAfter.firstIndex(where: { $0.id == photo.id }) {
            // Photo is still visible: move to the next one.
            if newIndex + 1 < visibleAfter.count {
                currentID = visibleAfter[newIndex + 1].id
                isZoomed = false
            }
        } else {
            // Photo left the current filter: stay at the same position.
            currentID = visibleAfter[min(indexBefore, visibleAfter.count - 1)].id
            isZoomed = false
        }
        saveSession()
    }

    func toggleSelected() { toggle(.selected) }
    func toggleRejected() { toggle(.rejected) }

    // MARK: Export

    func exportSelected() {
        guard let folder = folderURL, !isExporting else { return }
        let picks = photos.filter { status(of: $0) == .selected }
        guard !picks.isEmpty else {
            statusMessage = "Nothing selected yet. Press Space on the photos you want."
            return
        }
        isExporting = true
        statusMessage = "Exporting \(picks.count) selected photos…"
        let destination = folder.appendingPathComponent("Selected", isDirectory: true)

        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (copied: Int, files: Int, skipped: Int, failed: Int) in
                let fm = FileManager.default
                try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
                var copied = 0, files = 0, skipped = 0, failed = 0
                for photo in picks {
                    var photoCopied = false
                    for source in [photo.url] + photo.sidecars {
                        let target = destination.appendingPathComponent(source.lastPathComponent)
                        if fm.fileExists(atPath: target.path) {
                            skipped += 1
                            continue
                        }
                        do {
                            try fm.copyItem(at: source, to: target)
                            files += 1
                            photoCopied = true
                        } catch {
                            failed += 1
                        }
                    }
                    if photoCopied { copied += 1 }
                }
                return (copied, files, skipped, failed)
            }.value

            isExporting = false
            lastExportURL = destination
            var message = "Exported \(result.copied) photos (\(result.files) files) to Selected"
            if result.skipped > 0 { message += " · \(result.skipped) already there, skipped" }
            if result.failed > 0 { message += " · \(result.failed) failed" }
            statusMessage = message
        }
    }

    func revealExport() {
        guard let lastExportURL = lastExportURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastExportURL])
    }

    // MARK: Session (marks survive closing the app)

    private var sessionFileURL: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                     in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("RAWPicker", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("session.json")
    }

    private func saveSession() {
        guard let folder = folderURL, let file = sessionFileURL else { return }
        let session = Session(
            folderPath: folder.path,
            includeSubfolders: includeSubfolders,
            statuses: statuses.mapValues { $0.rawValue },
            currentID: currentID,
            filter: filter.rawValue
        )
        if let data = try? JSONEncoder().encode(session) {
            try? data.write(to: file, options: .atomic)
        }
    }

    func restoreSession() {
        guard let file = sessionFileURL,
              let data = try? Data(contentsOf: file),
              let session = try? JSONDecoder().decode(Session.self, from: data) else { return }
        let folder = URL(fileURLWithPath: session.folderPath)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }

        isRestoring = true
        includeSubfolders = session.includeSubfolders
        filter = PhotoFilter(rawValue: session.filter) ?? .all
        statuses = session.statuses.compactMapValues { PhotoStatus(rawValue: $0) }
        currentID = session.currentID
        folderURL = folder
        isRestoring = false
        scan(folder: folder, restoring: true)
    }
}

// MARK: - Views

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @State private var previewImage: NSImage?
    @State private var zoomImage: NSImage?
    @State private var isLoadingZoom = false
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            preview
            Divider()
            filmstrip
            Divider()
            statusBar
        }
        .frame(minWidth: 1080, minHeight: 720)
        .preferredColorScheme(.dark)
        .onAppear {
            installKeyMonitor()
            if state.folderURL == nil { state.restoreSession() }
        }
        .onDisappear { removeKeyMonitor() }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    DispatchQueue.main.async { state.openFolder(url) }
                }
            }
            return true
        }
        .task(id: state.currentID) { await loadPreview() }
        .task(id: state.isZoomed) { await loadZoomIfNeeded() }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            Text("RAW Picker")
                .font(.headline)
            Button("Open Folder…") { state.openFolderPanel() }
            if let folder = state.folderURL {
                Text("\(folder.lastPathComponent) · \(state.photos.count) photos")
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Toggle("Subfolders", isOn: $state.includeSubfolders)
                .toggleStyle(.checkbox)
                .disabled(state.folderURL == nil)
            Picker("", selection: $state.filter) {
                ForEach(PhotoFilter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 360)
            if state.isExporting || state.isScanning {
                ProgressView().controlSize(.small)
            }
            Button("Export Selected (\(state.selectedCount))") { state.exportSelected() }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(state.selectedCount == 0 || state.isExporting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            Color.black
            if let photo = state.currentPhoto {
                if state.isZoomed, let image = zoomImage ?? previewImage {
                    zoomView(image: image)
                } else if let image = previewImage {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(10)
                } else {
                    ProgressView()
                }

                VStack {
                    HStack {
                        Text(photoLabel(photo))
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .cornerRadius(6)
                        Spacer()
                        statusBadge(photo)
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        Text(state.isZoomed ? "100% · Z to fit" : "Z = Zoom 100%")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .cornerRadius(6)
                    }
                }
                .padding(12)

                if isLoadingZoom {
                    VStack {
                        ProgressView()
                        Text("Loading full resolution…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(14)
                    .background(Color.black.opacity(0.65))
                    .cornerRadius(10)
                }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 52))
                        .foregroundColor(.secondary)
                    Text(state.folderURL == nil
                         ? "Open a folder of RAW photos, or drop it here."
                         : "No photos match this filter.")
                        .foregroundColor(.secondary)
                    Button("Open Folder…") { state.openFolderPanel() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onTapGesture(count: 2) {
            if state.currentPhoto != nil { state.isZoomed.toggle() }
        }
    }

    private func zoomView(image: NSImage) -> some View {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let width = max(image.size.width / scale, 1)
        let height = max(image.size.height / scale, 1)
        return ScrollView([.horizontal, .vertical], showsIndicators: true) {
            Image(nsImage: image)
                .resizable()
                .frame(width: width, height: height)
                .id("zoomImage")
        }
    }

    private func photoLabel(_ photo: Photo) -> String {
        let visible = state.visiblePhotos
        let position = (state.currentVisibleIndex ?? 0) + 1
        return "\(photo.name) · \(position) / \(visible.count)"
    }

    @ViewBuilder
    private func statusBadge(_ photo: Photo) -> some View {
        switch state.status(of: photo) {
        case .selected:
            Text("✓ SELECTED")
                .font(.caption.bold())
                .foregroundColor(Color(red: 0.02, green: 0.17, blue: 0.07))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.green)
                .cornerRadius(999)
        case .rejected:
            Text("✕ REJECTED")
                .font(.caption.bold())
                .foregroundColor(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.red)
                .cornerRadius(999)
        case .none:
            EmptyView()
        }
    }

    // MARK: Filmstrip

    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(state.visiblePhotos) { photo in
                        ThumbnailView(photo: photo,
                                      status: state.status(of: photo),
                                      isCurrent: photo.id == state.currentPhoto?.id)
                            .id(photo.id)
                            .onTapGesture { state.setCurrent(photo) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .frame(height: 108)
            .background(Color(red: 0.09, green: 0.09, blue: 0.10))
            .onChange(of: state.currentID) { newID in
                if let newID = newID {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
    }

    // MARK: Status bar

    private var statusBar: some View {
        HStack(spacing: 14) {
            Text(state.statusMessage)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            if state.lastExportURL != nil {
                Button("Reveal in Finder") { state.revealExport() }
                    .font(.caption)
            }
            Spacer()
            Text("← → Navigate · Space Select · X Reject · Z Zoom · F Filter · ⌘O Open · ⌘E Export")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    // MARK: Loading

    private func loadPreview() async {
        zoomImage = nil
        guard let photo = state.currentPhoto else {
            previewImage = nil
            return
        }
        // Fast path: embedded preview, downscaled to about screen size.
        previewImage = await ImageLoader.shared.image(url: photo.url, maxPixel: 1600)
        guard !Task.isCancelled else { return }

        // Warm the cache for neighbours so arrow-key culling never waits.
        let visible = state.visiblePhotos
        if let index = visible.firstIndex(where: { $0.id == photo.id }) {
            var neighbours: [URL] = []
            for offset in [1, -1, 2, -2, 3, -3, 4, -4] {
                let i = index + offset
                if visible.indices.contains(i) { neighbours.append(visible[i].url) }
            }
            ImageLoader.shared.prefetch(urls: neighbours, maxPixel: 1600)
        }
    }

    private func loadZoomIfNeeded() async {
        guard state.isZoomed, let photo = state.currentPhoto else { return }
        isLoadingZoom = true
        // Slow path, only on zoom: decode the full RAW for a true focus check.
        let image = await ImageLoader.shared.image(url: photo.url, maxPixel: 9000, always: true)
        if !Task.isCancelled, state.currentPhoto?.id == photo.id {
            zoomImage = image
        }
        isLoadingZoom = false
    }

    // MARK: Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleKey(event)
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor = keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || modifiers.contains(.option) || modifiers.contains(.control) {
            return event // let ⌘O / ⌘E and friends through
        }
        switch event.keyCode {
        case 49: // Space
            state.toggleSelected()
            return nil
        case 123: // Left arrow
            state.move(by: -1)
            return nil
        case 124: // Right arrow
            state.move(by: 1)
            return nil
        case 126: // Up arrow
            state.move(by: -1)
            return nil
        case 125: // Down arrow
            state.move(by: 1)
            return nil
        case 116: // Page Up
            state.move(by: -10)
            return nil
        case 121: // Page Down
            state.move(by: 10)
            return nil
        case 115: // Home
            state.moveToStart()
            return nil
        case 119: // End
            state.moveToEnd()
            return nil
        case 53: // Escape
            if state.isZoomed { state.isZoomed = false; return nil }
            return event
        default:
            break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "x":
            state.toggleRejected()
            return nil
        case "z":
            if state.currentPhoto != nil { state.isZoomed.toggle() }
            return nil
        case "f":
            state.cycleFilter()
            return nil
        default:
            return event
        }
    }
}

struct ThumbnailView: View {
    let photo: Photo
    let status: PhotoStatus
    let isCurrent: Bool
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let image = image {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color(red: 0.16, green: 0.16, blue: 0.17)
                            .overlay(
                                Image(systemName: "photo")
                                    .foregroundColor(.secondary)
                            )
                    }
                }
                .frame(width: 104, height: 68)
                .clipped()
                .cornerRadius(6)
                .opacity(status == .rejected ? 0.45 : 1)

                if status == .selected {
                    badge(symbol: "✓", background: .green,
                          foreground: Color(red: 0.02, green: 0.17, blue: 0.07))
                } else if status == .rejected {
                    badge(symbol: "✕", background: .red, foreground: .white)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(borderColor, lineWidth: isCurrent ? 3 : 2)
            )

            Text(photo.name)
                .font(.system(size: 10))
                .foregroundColor(isCurrent ? .primary : .secondary)
                .lineLimit(1)
                .frame(width: 104)
        }
        .task(id: photo.id) {
            image = await ImageLoader.shared.image(url: photo.url, maxPixel: 320)
        }
    }

    private var borderColor: Color {
        if isCurrent { return .white }
        if status == .selected { return .green }
        if status == .rejected { return .red }
        return Color.clear
    }

    private func badge(symbol: String, background: Color, foreground: Color) -> some View {
        Text(symbol)
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(foreground)
            .frame(width: 18, height: 18)
            .background(background)
            .clipShape(Circle())
            .padding(4)
    }
}

// MARK: - App

@main
struct RAWPickerApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("RAW Picker") {
            ContentView()
                .environmentObject(state)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Folder…") { state.openFolderPanel() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Export Selected") { state.exportSelected() }
                    .keyboardShortcut("e", modifiers: .command)
            }
        }
    }
}
