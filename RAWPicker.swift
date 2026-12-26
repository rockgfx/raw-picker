// Raw Picker - Rock Studio v0.2.2
// Lightweight RAW photo culling for macOS, by Rock Studio.
// Browse fast with embedded previews, select with Space, rate with 1-5,
// label with 6-9, then copy/move the picks or send them to Lightroom.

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

enum ColourLabel: String, Codable, CaseIterable {
    case none
    case red
    case yellow
    case green
    case blue

    var displayName: String {
        switch self {
        case .none: return "No Label"
        case .red: return "Red"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        }
    }

    /// Name Lightroom expects in xmp:Label.
    var xmpName: String { displayName }

    var color: Color {
        switch self {
        case .none: return Color.clear
        case .red: return Color.red
        case .yellow: return Color.yellow
        case .green: return Color.green
        case .blue: return Color.blue
        }
    }
}

enum PhotoFilter: String, CaseIterable, Codable {
    case all = "All"
    case selected = "Selected"
    case unselected = "Unselected"
    case rejected = "Rejected"
    case stars1 = "Stars ≥ 1"
    case stars2 = "Stars ≥ 2"
    case stars3 = "Stars ≥ 3"
    case stars4 = "Stars ≥ 4"
    case stars5 = "Stars = 5"

    var minStars: Int {
        switch self {
        case .stars1: return 1
        case .stars2: return 2
        case .stars3: return 3
        case .stars4: return 4
        case .stars5: return 5
        default: return 0
        }
    }
}

enum SortOrder: String, Codable, CaseIterable {
    case name = "Name"
    case date = "Date"
}

enum ExportSource: String, CaseIterable {
    case selected = "Selected (Space)"
    case stars = "Stars at least"
    case selectedOrStarred = "Selected or starred"
}

enum ExportMode: String, CaseIterable {
    case copy = "Copy"
    case move = "Move"
}

/// What "Clear All Marks…" wipes, in one undoable step.
enum ClearKind {
    case marks
    case ratings
    case labels
    case everything

    var title: String {
        switch self {
        case .marks: return "Clear Selection Marks"
        case .ratings: return "Clear Ratings"
        case .labels: return "Clear Labels"
        case .everything: return "Clear Everything"
        }
    }
}

struct Photo: Identifiable, Hashable {
    let id: String          // path relative to the opened folder
    let url: URL            // primary file (RAW when present, otherwise JPG/HEIC/TIF)
    let sidecars: [URL]     // same-name JPG / XMP files exported together with the RAW
    let modifiedDate: Date
    var name: String { url.lastPathComponent }
}

struct FolderEntry: Identifiable, Hashable {
    let url: URL
    let photoCount: Int
    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

struct Session: Codable {
    var folderPath: String
    var includeSubfolders: Bool
    var statuses: [String: String]
    var currentID: String?
    var filter: String
    // Added in v0.2; optional so v0.1 session files still decode.
    var ratings: [String: Int]?
    var labels: [String: String]?
    var sortOrder: String?
}

/// One undoable change to a photo's marks.
struct MarkChange {
    let photoID: String
    let oldStatus: PhotoStatus
    let newStatus: PhotoStatus
    let oldRating: Int
    let newRating: Int
    let oldLabel: ColourLabel
    let newLabel: ColourLabel
    let previousCurrentID: String?
    let newCurrentID: String?
}

struct PhotoInfo {
    let pixelWidth: Int
    let pixelHeight: Int
    let exifText: String
}

final class PhotoInfoBox {
    let info: PhotoInfo
    init(_ info: PhotoInfo) { self.info = info }
}

// MARK: - Image loading (embedded previews first, full decode only past 50% zoom)

final class ImageLoader {
    static let shared = ImageLoader()

    private let previewCache = NSCache<NSString, NSImage>()
    private let thumbCache = NSCache<NSString, NSImage>()
    private let infoCache = NSCache<NSString, PhotoInfoBox>()

    private init() {
        previewCache.countLimit = 24
        thumbCache.countLimit = 600
        infoCache.countLimit = 600
    }

    private func cacheKey(_ url: URL, _ maxPixel: Int) -> NSString {
        "\(url.path)|\(maxPixel)" as NSString
    }

    /// Synchronous decode. Call from a background queue only.
    /// With `always == false` ImageIO uses the preview embedded in the RAW file
    /// when one exists, which is what makes browsing fast and light.
    /// With `always == true` it decodes the full image (used only past 50% zoom).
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
        // JPEGs (and some HEIC/TIF) carry a tiny EXIF thumbnail (~160px).
        // If ImageIO handed us that instead of a real preview, decode the
        // image itself. RAW embedded previews are large, so they keep the
        // fast path and never reach this branch.
        if !always {
            let producedMax = max(cgImage.width, cgImage.height)
            if producedMax * 2 < maxPixel,
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? NSDictionary {
                let originalMax = max((props["PixelWidth"] as? NSNumber)?.intValue ?? 0,
                                      (props["PixelHeight"] as? NSNumber)?.intValue ?? 0)
                if originalMax > producedMax {
                    var decodeOptions = options
                    decodeOptions[kCGImageSourceCreateThumbnailFromImageIfAbsent] = nil
                    decodeOptions[kCGImageSourceCreateThumbnailFromImageAlways] = true
                    if let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, decodeOptions as CFDictionary) {
                        return NSImage(cgImage: decoded,
                                       size: NSSize(width: decoded.width, height: decoded.height))
                    }
                }
            }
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

    // MARK: EXIF / dimensions (async, cached, never blocks browsing)

    func info(url: URL) async -> PhotoInfo? {
        let key = url.path as NSString
        if let cached = infoCache.object(forKey: key) { return cached.info }
        let loaded = await Task.detached(priority: .utility) { [self] in
            makeInfo(url: url)
        }.value
        if let loaded = loaded {
            infoCache.setObject(PhotoInfoBox(loaded), forKey: key)
        }
        return loaded
    }

    private func makeInfo(url: URL) -> PhotoInfo? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? NSDictionary
        else { return nil }

        var width = (props["PixelWidth"] as? NSNumber)?.intValue ?? 0
        var height = (props["PixelHeight"] as? NSNumber)?.intValue ?? 0
        let orientation = (props["Orientation"] as? NSNumber)?.intValue ?? 1
        if orientation >= 5 && orientation <= 8 {
            swap(&width, &height)
        }

        let exif = props["{Exif}"] as? NSDictionary
        var parts: [String] = []

        if let isoArray = exif?["ISOSpeedRatings"] as? [NSNumber], let iso = isoArray.first {
            parts.append("ISO \(iso.intValue)")
        } else if let iso = exif?["ISOSpeedRatings"] as? NSNumber {
            parts.append("ISO \(iso.intValue)")
        }
        if let fNumber = (exif?["FNumber"] as? NSNumber)?.doubleValue, fNumber > 0 {
            parts.append(String(format: "f/%.1f", fNumber))
        }
        if let exposure = (exif?["ExposureTime"] as? NSNumber)?.doubleValue, exposure > 0 {
            if exposure >= 1 {
                parts.append(String(format: "%.1fs", exposure))
            } else {
                parts.append("1/\(Int((1.0 / exposure).rounded()))s")
            }
        }
        if let focal = (exif?["FocalLength"] as? NSNumber)?.doubleValue, focal > 0 {
            parts.append("\(Int(focal.rounded()))mm")
        }
        if let lens = exif?["LensModel"] as? String, !lens.isEmpty {
            parts.append(lens)
        }
        if let dateText = exif?["DateTimeOriginal"] as? String, dateText.count >= 16 {
            // "2026:12:26 17:30:00" -> "2026-12-26 17:30"
            let cleaned = dateText.replacingOccurrences(of: ":", with: "-", options: [], range: dateText.startIndex..<dateText.index(dateText.startIndex, offsetBy: 10))
            parts.append(String(cleaned.prefix(16)))
        }
        if width > 0 && height > 0 {
            parts.append("\(width)×\(height)")
        }

        return PhotoInfo(pixelWidth: width, pixelHeight: height,
                         exifText: parts.joined(separator: " · "))
    }
}

// MARK: - App state

@MainActor
final class AppState: ObservableObject {
    @Published var folderURL: URL?
    @Published var photos: [Photo] = []
    @Published var statuses: [String: PhotoStatus] = [:]
    @Published var ratings: [String: Int] = [:]
    @Published var labels: [String: ColourLabel] = [:]
    @Published var currentID: String?
    @Published var isExporting = false
    @Published var exportProgress: Double = 0
    @Published var isScanning = false
    @Published var statusMessage = "Open a folder to start culling."
    @Published var lastExportURL: URL?
    @Published var sidebarFolders: [FolderEntry] = []
    @Published var recentFolders: [URL] = []

    /// 0 = Fit, otherwise fraction of original pixels (0.25 / 0.5 / 1.0 / pinch).
    @Published var zoomScale: Double = 0
    /// Cmd/Shift-click group selection (photo ids), for right-click batch actions.
    @Published var groupSelection: Set<String> = []
    private var lastClickedID: String?
    /// Photos waiting on the Move-to-Trash confirmation alert.
    @Published var pendingTrashPhotos: [Photo] = []
    @Published var pendingTrashIsRejected = false
    @Published var showTrashConfirm = false
    @Published var compareMode = false
    @Published var gridMode = false
    @Published var showExportSheet = false
    @Published var showHelpSheet = false

    /// Each entry is one undo step: a single photo, a group, or a clear-all.
    @Published private(set) var undoStack: [[MarkChange]] = []
    @Published private(set) var redoStack: [[MarkChange]] = []
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    // Persisted UI preferences.
    @Published var filmstripSize: Double {
        didSet { UserDefaults.standard.set(filmstripSize, forKey: "filmstripSize") }
    }
    @Published var showSidebar: Bool {
        didSet { UserDefaults.standard.set(showSidebar, forKey: "showSidebar") }
    }
    @Published var showFilmstrip: Bool {
        didSet { UserDefaults.standard.set(showFilmstrip, forKey: "showFilmstrip") }
    }
    @Published var showEXIF: Bool {
        didSet { UserDefaults.standard.set(showEXIF, forKey: "showEXIF") }
    }

    // Export settings (persisted where it makes sense).
    @Published var exportSource: ExportSource = .selected
    @Published var exportMinStars: Int = 4
    @Published var exportMode: ExportMode {
        didSet { UserDefaults.standard.set(exportMode.rawValue, forKey: "exportMode") }
    }
    @Published var exportDestinationPath: String? {
        didSet {
            if let exportDestinationPath = exportDestinationPath {
                UserDefaults.standard.set(exportDestinationPath, forKey: "exportDestinationPath")
            } else {
                UserDefaults.standard.removeObject(forKey: "exportDestinationPath")
            }
        }
    }
    @Published var exportIncludeSidecars: Bool {
        didSet { UserDefaults.standard.set(exportIncludeSidecars, forKey: "exportIncludeSidecars") }
    }
    @Published var exportWriteXMP: Bool {
        didSet { UserDefaults.standard.set(exportWriteXMP, forKey: "exportWriteXMP") }
    }
    @Published var exportSendToLightroom = false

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
    @Published var sortOrder: SortOrder = .name {
        didSet {
            guard !isRestoring else { return }
            sortPhotos()
            saveSession()
        }
    }

    private var isRestoring = false

    init() {
        let defaults = UserDefaults.standard
        let savedSize = defaults.double(forKey: "filmstripSize")
        filmstripSize = savedSize > 0 ? min(max(savedSize, 64), 240) : 104
        showSidebar = defaults.object(forKey: "showSidebar") as? Bool ?? true
        showFilmstrip = defaults.object(forKey: "showFilmstrip") as? Bool ?? true
        showEXIF = defaults.object(forKey: "showEXIF") as? Bool ?? true
        exportMode = ExportMode(rawValue: defaults.string(forKey: "exportMode") ?? "") ?? .copy
        exportDestinationPath = defaults.string(forKey: "exportDestinationPath")
        exportIncludeSidecars = defaults.object(forKey: "exportIncludeSidecars") as? Bool ?? true
        exportWriteXMP = defaults.object(forKey: "exportWriteXMP") as? Bool ?? true
        let recents = defaults.stringArray(forKey: "recentFolders") ?? []
        recentFolders = recents.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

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
        default:
            let minimum = filter.minStars
            return photos.filter { rating(of: $0) >= minimum }
        }
    }

    var currentPhoto: Photo? {
        guard let currentID = currentID else { return visiblePhotos.first }
        return photos.first { $0.id == currentID } ?? visiblePhotos.first
    }

    /// The photo after the current one in the visible list (compare mode right pane).
    var nextPhoto: Photo? {
        let visible = visiblePhotos
        guard let index = currentVisibleIndex, index + 1 < visible.count else { return nil }
        return visible[index + 1]
    }

    var currentVisibleIndex: Int? {
        guard let current = currentPhoto else { return nil }
        return visiblePhotos.firstIndex { $0.id == current.id }
    }

    var selectedCount: Int { photos.filter { status(of: $0) == .selected }.count }
    var rejectedCount: Int { photos.filter { status(of: $0) == .rejected }.count }
    var markedCount: Int { photos.filter { status(of: $0) != PhotoStatus.none }.count }
    var ratedCount: Int { photos.filter { rating(of: $0) > 0 }.count }
    var labelledCount: Int { photos.filter { label(of: $0) != ColourLabel.none }.count }

    func status(of photo: Photo) -> PhotoStatus {
        statuses[photo.id] ?? PhotoStatus.none
    }

    func rating(of photo: Photo) -> Int {
        ratings[photo.id] ?? 0
    }

    func label(of photo: Photo) -> ColourLabel {
        labels[photo.id] ?? ColourLabel.none
    }

    var exportPhotos: [Photo] {
        switch exportSource {
        case .selected:
            return photos.filter { status(of: $0) == .selected }
        case .stars:
            return photos.filter { rating(of: $0) >= exportMinStars }
        case .selectedOrStarred:
            return photos.filter { status(of: $0) == .selected || rating(of: $0) >= exportMinStars }
        }
    }

    var exportDestinationURL: URL? {
        if let path = exportDestinationPath, !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return folderURL?.appendingPathComponent("Selected", isDirectory: true)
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
        let changingFolder = folderURL?.standardizedFileURL.path != folder.standardizedFileURL.path

        // Marks belong to one folder only. Save the folder we are leaving,
        // then load this folder's own marks (or start clean) so selections
        // never carry over to a different folder with the same file names.
        if changingFolder, folderURL != nil {
            saveSession()
            undoStack = []
            redoStack = []
        }
        isRestoring = true
        if let session = loadSession(for: folder) {
            includeSubfolders = session.includeSubfolders
            filter = PhotoFilter(rawValue: session.filter) ?? .all
            statuses = session.statuses.compactMapValues { PhotoStatus(rawValue: $0) }
            ratings = session.ratings ?? [:]
            labels = (session.labels ?? [:]).compactMapValues { ColourLabel(rawValue: $0) }
            sortOrder = SortOrder(rawValue: session.sortOrder ?? "") ?? .name
            currentID = session.currentID
        } else if changingFolder {
            filter = .all
            statuses = [:]
            ratings = [:]
            labels = [:]
            currentID = nil
        }
        folderURL = folder
        groupSelection = []
        lastClickedID = nil
        isRestoring = false
        lastExportURL = nil
        zoomScale = 0
        rememberRecent(folder)
        scan(folder: folder, restoring: true)
    }

    private func rememberRecent(_ folder: URL) {
        var recents = recentFolders.filter {
            $0.standardizedFileURL.path != folder.standardizedFileURL.path
        }
        recents.insert(folder, at: 0)
        recentFolders = Array(recents.prefix(8))
        UserDefaults.standard.set(recentFolders.map { $0.path }, forKey: "recentFolders")
    }

    private func scan(folder: URL, restoring: Bool) {
        isScanning = true
        statusMessage = "Scanning \(folder.lastPathComponent)…"
        let includeSub = includeSubfolders
        let order = sortOrder
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                Self.collectPhotos(folder: folder, includeSubfolders: includeSub)
            }.value
            let entries = await Task.detached(priority: .utility) {
                Self.sidebarEntries(root: folder)
            }.value
            // Ignore stale scans if the user already moved to another folder.
            guard folderURL?.standardizedFileURL.path == folder.standardizedFileURL.path else { return }
            photos = Self.sorted(found, by: order)
            sidebarFolders = entries
            if !restoring {
                // Keep marks for files that still exist, drop the rest.
                let ids = Set(found.map { $0.id })
                statuses = statuses.filter { ids.contains($0.key) }
                ratings = ratings.filter { ids.contains($0.key) }
                labels = labels.filter { ids.contains($0.key) }
                if currentID == nil || !ids.contains(currentID ?? "") {
                    currentID = photos.first?.id
                }
            }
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

    nonisolated private static func sorted(_ list: [Photo], by order: SortOrder) -> [Photo] {
        switch order {
        case .name:
            return list.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        case .date:
            return list.sorted {
                if $0.modifiedDate != $1.modifiedDate { return $0.modifiedDate < $1.modifiedDate }
                return $0.id.localizedStandardCompare($1.id) == .orderedAscending
            }
        }
    }

    private func sortPhotos() {
        photos = Self.sorted(photos, by: sortOrder)
    }

    /// Root folder + its immediate subfolders with shallow photo counts.
    nonisolated private static func sidebarEntries(root: URL) -> [FolderEntry] {
        let fm = FileManager.default
        var entries = [FolderEntry(url: root, photoCount: shallowPhotoCount(in: root))]
        let children = (try? fm.contentsOfDirectory(at: root,
                                                    includingPropertiesForKeys: [.isDirectoryKey],
                                                    options: [.skipsHiddenFiles])) ?? []
        let subfolders = children.filter { child in
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory == true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for subfolder in subfolders {
            entries.append(FolderEntry(url: subfolder, photoCount: shallowPhotoCount(in: subfolder)))
        }
        return entries
    }

    /// Count shots (RAW+JPG pair = one) directly inside a folder.
    nonisolated private static func shallowPhotoCount(in folder: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder,
                                                                  includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])) ?? []
        var bases = Set<String>()
        for file in files {
            let ext = file.pathExtension.lowercased()
            if rawExtensions.contains(ext) || imageExtensions.contains(ext) {
                bases.insert(file.deletingPathExtension().lastPathComponent.lowercased())
            }
        }
        return bases.count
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
            let modified = (try? primary.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date.distantPast
            result.append(Photo(id: relativePath(of: primary, in: folder),
                                url: primary,
                                sidecars: sidecars,
                                modifiedDate: modified))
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
        saveSession()
    }

    private func ensureCurrentVisible() {
        let visible = visiblePhotos
        guard !visible.isEmpty else { return }
        if let currentID = currentID, visible.contains(where: { $0.id == currentID }) {
            return
        }
        currentID = visible.first?.id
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

    /// Advance after marking, following the v0.1 rules: next visible photo,
    /// or stay at the same position if the photo left the current filter.
    private func advanceAfterMarking(photo: Photo, indexBefore: Int) {
        let visibleAfter = visiblePhotos
        if visibleAfter.isEmpty {
            currentID = nil
        } else if let newIndex = visibleAfter.firstIndex(where: { $0.id == photo.id }) {
            if newIndex + 1 < visibleAfter.count {
                currentID = visibleAfter[newIndex + 1].id
            }
        } else {
            currentID = visibleAfter[min(indexBefore, visibleAfter.count - 1)].id
        }
    }

    private func recordChange(photo: Photo,
                              oldStatus: PhotoStatus, oldRating: Int, oldLabel: ColourLabel,
                              previousCurrentID: String?) {
        let change = MarkChange(photoID: photo.id,
                                oldStatus: oldStatus, newStatus: status(of: photo),
                                oldRating: oldRating, newRating: rating(of: photo),
                                oldLabel: oldLabel, newLabel: label(of: photo),
                                previousCurrentID: previousCurrentID,
                                newCurrentID: currentID)
        recordChanges([change])
    }

    private func recordChanges(_ changes: [MarkChange]) {
        guard !changes.isEmpty else { return }
        undoStack.append(changes)
        if undoStack.count > 100 { undoStack.removeFirst(undoStack.count - 100) }
        redoStack = []
    }

    /// Apply one mark/rating/label change to many photos as a single undo step.
    /// A nil argument leaves that aspect of each photo untouched.
    func batchUpdate(_ targets: [Photo],
                     mark: PhotoStatus? = nil,
                     rating newRating: Int? = nil,
                     label newLabel: ColourLabel? = nil) {
        guard !targets.isEmpty else { return }
        let previousCurrentID = currentID
        var changes: [MarkChange] = []
        for photo in targets {
            let oldStatus = status(of: photo)
            let oldRating = rating(of: photo)
            let oldLabel = label(of: photo)
            if let mark = mark {
                statuses[photo.id] = mark
            }
            if let newRating = newRating {
                ratings[photo.id] = newRating > 0 ? min(newRating, 5) : nil
            }
            if let newLabel = newLabel {
                labels[photo.id] = newLabel == ColourLabel.none ? nil : newLabel
            }
            changes.append(MarkChange(photoID: photo.id,
                                      oldStatus: oldStatus, newStatus: status(of: photo),
                                      oldRating: oldRating, newRating: rating(of: photo),
                                      oldLabel: oldLabel, newLabel: label(of: photo),
                                      previousCurrentID: previousCurrentID,
                                      newCurrentID: currentID))
        }
        recordChanges(changes)
        ensureCurrentVisible()
        updateMarkStatusMessage()
        saveSession()
    }

    /// Clear marks / ratings / labels / everything on all photos, one undo step.
    func clearAll(_ kind: ClearKind) {
        switch kind {
        case .marks:
            batchUpdate(photos.filter { status(of: $0) != PhotoStatus.none },
                        mark: PhotoStatus.none)
        case .ratings:
            batchUpdate(photos.filter { rating(of: $0) > 0 }, rating: 0)
        case .labels:
            batchUpdate(photos.filter { label(of: $0) != ColourLabel.none },
                        label: ColourLabel.none)
        case .everything:
            batchUpdate(photos.filter {
                status(of: $0) != PhotoStatus.none || rating(of: $0) > 0
                    || label(of: $0) != ColourLabel.none
            }, mark: PhotoStatus.none, rating: 0, label: ColourLabel.none)
        }
        statusMessage = "\(kind.title) done · ⌘Z to undo · \(selectedCount) selected · \(photos.count) total"
    }

    // MARK: Group selection (Cmd-click / Shift-click) and context-menu targets

    /// Click in filmstrip/grid. SwiftUI tap gestures do not report modifier
    /// keys, so read them from NSEvent at click time.
    func handlePhotoClick(_ photo: Photo) {
        let modifiers = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) {
            if groupSelection.contains(photo.id) {
                groupSelection.remove(photo.id)
            } else {
                groupSelection.insert(photo.id)
            }
            lastClickedID = photo.id
            setCurrent(photo)
        } else if modifiers.contains(.shift),
                  let anchorID = lastClickedID,
                  let anchorIndex = visiblePhotos.firstIndex(where: { $0.id == anchorID }),
                  let clickIndex = visiblePhotos.firstIndex(where: { $0.id == photo.id }) {
            let range = min(anchorIndex, clickIndex)...max(anchorIndex, clickIndex)
            groupSelection = Set(visiblePhotos[range].map { $0.id })
            setCurrent(photo)
        } else {
            groupSelection = []
            lastClickedID = photo.id
            setCurrent(photo)
        }
    }

    func clearGroup() {
        groupSelection = []
    }

    /// Photos a right-click on `photo` acts on: the whole group when the
    /// clicked photo is in it, otherwise just that photo.
    func contextTargets(for photo: Photo) -> [Photo] {
        if groupSelection.contains(photo.id), groupSelection.count > 1 {
            return photos.filter { groupSelection.contains($0.id) }
        }
        return [photo]
    }

    /// Right-clicking outside the group makes that photo current and drops
    /// the group, so the menu action matches what is on screen.
    func prepareContextAction(for photo: Photo) -> [Photo] {
        let targets = contextTargets(for: photo)
        if targets.count == 1 {
            groupSelection = []
            lastClickedID = photo.id
            setCurrent(photo)
        }
        return targets
    }

    private func updateMarkStatusMessage() {
        statusMessage = "\(selectedCount) selected · \(rejectedCount) rejected · \(photos.count) total"
    }

    /// Toggle a mark on the current photo, then advance so culling stays one-handed.
    private func toggle(_ mark: PhotoStatus) {
        guard let photo = currentPhoto else { return }
        let indexBefore = currentVisibleIndex ?? 0
        let oldStatus = status(of: photo)
        let oldRating = rating(of: photo)
        let oldLabel = label(of: photo)
        let previousCurrentID = currentID

        if oldStatus == mark {
            statuses[photo.id] = PhotoStatus.none
        } else {
            statuses[photo.id] = mark
        }
        advanceAfterMarking(photo: photo, indexBefore: indexBefore)
        recordChange(photo: photo, oldStatus: oldStatus, oldRating: oldRating,
                     oldLabel: oldLabel, previousCurrentID: previousCurrentID)
        updateMarkStatusMessage()
        saveSession()
    }

    func toggleSelected() { toggle(.selected) }
    func toggleRejected() { toggle(.rejected) }

    /// Keys 1-5 rate and advance; 0 clears and stays.
    func setRating(_ value: Int) {
        guard let photo = currentPhoto else { return }
        let indexBefore = currentVisibleIndex ?? 0
        let oldStatus = status(of: photo)
        let oldRating = rating(of: photo)
        let oldLabel = label(of: photo)
        let previousCurrentID = currentID

        if value <= 0 {
            ratings[photo.id] = nil
        } else {
            ratings[photo.id] = min(value, 5)
        }
        if value > 0 {
            advanceAfterMarking(photo: photo, indexBefore: indexBefore)
        }
        recordChange(photo: photo, oldStatus: oldStatus, oldRating: oldRating,
                     oldLabel: oldLabel, previousCurrentID: previousCurrentID)
        updateMarkStatusMessage()
        saveSession()
    }

    /// Keys 6-9 toggle a colour label; no auto-advance.
    func toggleLabel(_ newLabel: ColourLabel) {
        guard let photo = currentPhoto else { return }
        let oldStatus = status(of: photo)
        let oldRating = rating(of: photo)
        let oldLabel = label(of: photo)
        let previousCurrentID = currentID

        if oldLabel == newLabel {
            labels[photo.id] = nil
        } else {
            labels[photo.id] = newLabel
        }
        recordChange(photo: photo, oldStatus: oldStatus, oldRating: oldRating,
                     oldLabel: oldLabel, previousCurrentID: previousCurrentID)
        updateMarkStatusMessage()
        saveSession()
    }

    func undo() {
        guard let changes = undoStack.popLast() else { return }
        for change in changes {
            apply(change, useOldValues: true)
        }
        redoStack.append(changes)
        currentID = changes.first?.previousCurrentID
        ensureCurrentVisible()
        updateMarkStatusMessage()
        saveSession()
    }

    func redo() {
        guard let changes = redoStack.popLast() else { return }
        for change in changes {
            apply(change, useOldValues: false)
        }
        undoStack.append(changes)
        currentID = changes.first?.newCurrentID
        ensureCurrentVisible()
        updateMarkStatusMessage()
        saveSession()
    }

    private func apply(_ change: MarkChange, useOldValues: Bool) {
        let statusValue = useOldValues ? change.oldStatus : change.newStatus
        let ratingValue = useOldValues ? change.oldRating : change.newRating
        let labelValue = useOldValues ? change.oldLabel : change.newLabel
        statuses[change.photoID] = statusValue
        if ratingValue > 0 {
            ratings[change.photoID] = ratingValue
        } else {
            ratings[change.photoID] = nil
        }
        if labelValue != ColourLabel.none {
            labels[change.photoID] = labelValue
        } else {
            labels[change.photoID] = nil
        }
    }

    // MARK: Zoom (Fit -> 25% -> 50% -> 100%, kept while navigating)

    static let zoomSteps: [Double] = [0, 0.25, 0.5, 1.0]

    func zoomStepUp() {
        let next = Self.zoomSteps.first { $0 > zoomScale + 0.001 } ?? 0
        withAnimation(.easeInOut(duration: 0.25)) { zoomScale = next }
    }

    func zoomStepDown() {
        let previous = Self.zoomSteps.last { $0 < zoomScale - 0.001 } ?? 0
        withAnimation(.easeInOut(duration: 0.25)) { zoomScale = previous }
    }

    func zoomReset() {
        withAnimation(.easeInOut(duration: 0.25)) { zoomScale = 0 }
    }

    var zoomLabel: String {
        if zoomScale <= 0 { return "Fit" }
        return "\(Int((zoomScale * 100).rounded()))%"
    }

    func adjustFilmstrip(by delta: Double) {
        filmstripSize = min(max(filmstripSize + delta, 64), 240)
    }

    // MARK: Rejected photos to Trash

    func trashRejected() {
        trashPhotos(photos.filter { status(of: $0) == .rejected }, noun: "rejected photos")
    }

    func trashPhotos(_ targets: [Photo], noun: String = "photos") {
        guard !targets.isEmpty, !isExporting else { return }
        isExporting = true
        statusMessage = "Moving \(targets.count) \(noun) to Trash…"
        Task {
            var trashedIDs = Set<String>()
            var failed = 0
            for photo in targets {
                let sources = [photo.url] + photo.sidecars
                let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
                    var allOK = true
                    for source in sources {
                        do {
                            try FileManager.default.trashItem(at: source, resultingItemURL: nil)
                        } catch {
                            allOK = false
                        }
                    }
                    return allOK
                }.value
                if ok {
                    trashedIDs.insert(photo.id)
                } else {
                    failed += 1
                }
            }
            photos = photos.filter { !trashedIDs.contains($0.id) }
            statuses = statuses.filter { !trashedIDs.contains($0.key) }
            ratings = ratings.filter { !trashedIDs.contains($0.key) }
            labels = labels.filter { !trashedIDs.contains($0.key) }
            groupSelection = groupSelection.filter { !trashedIDs.contains($0) }
            undoStack = []
            redoStack = []
            isExporting = false
            ensureCurrentVisible()
            var message = "Moved \(trashedIDs.count) \(noun) to Trash"
            if failed > 0 { message += " · \(failed) failed" }
            statusMessage = message
            saveSession()
        }
    }

    // MARK: Export

    func chooseExportDestination() {
        let panel = NSOpenPanel()
        panel.title = "Choose Export Folder"
        panel.prompt = "Choose"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let destination = exportDestinationURL {
            panel.directoryURL = destination.deletingLastPathComponent()
        } else if let folderURL = folderURL {
            panel.directoryURL = folderURL
        }
        if panel.runModal() == .OK, let url = panel.url {
            exportDestinationPath = url.path
        }
    }

    private struct ExportItem {
        let photo: Photo
        let rating: Int
        let label: ColourLabel
    }

    func performExport() {
        guard !isExporting else { return }
        let picks = exportPhotos
        guard !picks.isEmpty else {
            statusMessage = "Nothing to export with the current export source."
            return
        }
        guard let destination = exportDestinationURL else {
            statusMessage = "Choose an export folder first."
            return
        }
        let items = picks.map { ExportItem(photo: $0, rating: rating(of: $0), label: label(of: $0)) }
        let mode = exportMode
        let includeSidecars = exportIncludeSidecars
        let writeXMP = exportWriteXMP
        let sendAfter = exportSendToLightroom

        isExporting = true
        exportProgress = 0
        showExportSheet = false
        statusMessage = "\(mode == .copy ? "Copying" : "Moving") \(items.count) photos to \(destination.lastPathComponent)…"

        Task {
            var exportedPrimaries: [URL] = []
            var movedIDs = Set<String>()
            var donePhotos = 0
            var fileCount = 0
            var skipped = 0
            var failed = 0

            for (index, item) in items.enumerated() {
                let result = await Task.detached(priority: .userInitiated) { () -> (primary: URL?, files: Int, skipped: Int, failed: Int, moved: Bool) in
                    Self.exportOne(item: item, destination: destination, mode: mode,
                                   includeSidecars: includeSidecars, writeXMP: writeXMP)
                }.value
                if let primary = result.primary {
                    exportedPrimaries.append(primary)
                    donePhotos += 1
                    if result.moved { movedIDs.insert(item.photo.id) }
                }
                fileCount += result.files
                skipped += result.skipped
                failed += result.failed
                exportProgress = Double(index + 1) / Double(items.count)
            }

            if mode == .move && !movedIDs.isEmpty {
                photos = photos.filter { !movedIDs.contains($0.id) }
                statuses = statuses.filter { !movedIDs.contains($0.key) }
                ratings = ratings.filter { !movedIDs.contains($0.key) }
                labels = labels.filter { !movedIDs.contains($0.key) }
                groupSelection = groupSelection.filter { !movedIDs.contains($0) }
                undoStack = []
                redoStack = []
                ensureCurrentVisible()
            }

            isExporting = false
            exportProgress = 0
            lastExportURL = destination
            var message = "\(mode == .copy ? "Copied" : "Moved") \(donePhotos) photos (\(fileCount) files) to \(destination.lastPathComponent)"
            if skipped > 0 { message += " · \(skipped) already there, skipped" }
            if failed > 0 { message += " · \(failed) failed" }
            statusMessage = message
            saveSession()

            if sendAfter && !exportedPrimaries.isEmpty {
                sendToLightroom(urls: exportedPrimaries)
            }
        }
    }

    nonisolated private static func exportOne(item: ExportItem, destination: URL, mode: ExportMode,
                                              includeSidecars: Bool, writeXMP: Bool)
        -> (primary: URL?, files: Int, skipped: Int, failed: Int, moved: Bool) {
        let fm = FileManager.default
        try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var files = 0
        var skipped = 0
        var failed = 0
        var primaryTarget: URL?
        var primaryMoved = false

        var sources = [item.photo.url]
        if includeSidecars {
            sources += item.photo.sidecars
        }

        for source in sources {
            let target = destination.appendingPathComponent(source.lastPathComponent)
            let isPrimary = source == item.photo.url
            if fm.fileExists(atPath: target.path) {
                skipped += 1
                if isPrimary { primaryTarget = target }
                continue
            }
            do {
                if mode == .copy {
                    try fm.copyItem(at: source, to: target)
                } else {
                    try fm.moveItem(at: source, to: target)
                    if isPrimary { primaryMoved = true }
                }
                files += 1
                if isPrimary { primaryTarget = target }
            } catch {
                failed += 1
            }
        }

        // Write rating/label into the destination XMP so Lightroom sees them.
        if writeXMP, let primary = primaryTarget,
           item.rating > 0 || item.label != ColourLabel.none {
            let xmpURL = primary.deletingPathExtension().appendingPathExtension("xmp")
            writeRatingLabel(to: xmpURL, rating: item.rating, label: item.label)
        }

        return (primaryTarget, files, skipped, failed, primaryMoved)
    }

    nonisolated private static func writeRatingLabel(to xmpURL: URL, rating: Int, label: ColourLabel) {
        let fm = FileManager.default
        if fm.fileExists(atPath: xmpURL.path),
           let existing = try? String(contentsOf: xmpURL, encoding: .utf8) {
            var text = existing
            if rating > 0 {
                text = setXMPValue(in: text, name: "Rating", value: String(rating))
            }
            if label != ColourLabel.none {
                text = setXMPValue(in: text, name: "Label", value: label.xmpName)
            }
            try? text.write(to: xmpURL, atomically: true, encoding: .utf8)
            return
        }

        var attributes = ""
        if rating > 0 { attributes += " xmp:Rating=\"\(rating)\"" }
        if label != ColourLabel.none { attributes += " xmp:Label=\"\(label.xmpName)\"" }
        let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"\(attributes)/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        try? xmp.write(to: xmpURL, atomically: true, encoding: .utf8)
    }

    /// Update xmp:Name as attribute or element in existing XMP text, or add it.
    nonisolated private static func setXMPValue(in text: String, name: String, value: String) -> String {
        // Attribute form: xmp:Rating="3"
        if let regex = try? NSRegularExpression(pattern: "xmp:\(name)=\"[^\"]*\"") {
            let range = NSRange(text.startIndex..., in: text)
            if regex.firstMatch(in: text, range: range) != nil {
                return regex.stringByReplacingMatches(in: text, range: range,
                                                      withTemplate: "xmp:\(name)=\"\(value)\"")
            }
        }
        // Element form: <xmp:Rating>3</xmp:Rating>
        if let regex = try? NSRegularExpression(pattern: "<xmp:\(name)>[^<]*</xmp:\(name)>") {
            let range = NSRange(text.startIndex..., in: text)
            if regex.firstMatch(in: text, range: range) != nil {
                return regex.stringByReplacingMatches(in: text, range: range,
                                                      withTemplate: "<xmp:\(name)>\(value)</xmp:\(name)>")
            }
        }
        // Not present: insert an element before the first closing Description,
        // or an attribute into a self-closing Description tag.
        if let closeRange = text.range(of: "</rdf:Description>") {
            var result = text
            result.insert(contentsOf: "<xmp:\(name)>\(value)</xmp:\(name)>", at: closeRange.lowerBound)
            return result
        }
        if let descRange = text.range(of: "<rdf:Description") {
            var result = text
            let namespace = text.contains("xmlns:xmp=") ? "" : " xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\""
            result.insert(contentsOf: "\(namespace) xmp:\(name)=\"\(value)\"",
                          at: descRange.upperBound)
            return result
        }
        return text
    }

    // MARK: Context-menu file actions (single photo or group)

    /// Copy the files themselves, so they can be pasted in Finder.
    func copyFilesToClipboard(_ targets: [Photo]) {
        guard !targets.isEmpty else { return }
        var urls: [URL] = []
        for photo in targets {
            urls.append(photo.url)
            urls.append(contentsOf: photo.sidecars)
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        statusMessage = "Copied \(targets.count) photos (\(urls.count) files). Paste in Finder with ⌘V."
    }

    func revealInFinder(_ targets: [Photo]) {
        guard !targets.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(targets.map { $0.url })
    }

    /// Copy/Move the right-clicked photo(s) to a folder he picks or creates.
    /// Sidecars ride along; files already at the destination are skipped.
    func copyOrMoveToFolder(_ targets: [Photo], mode: ExportMode) {
        guard !targets.isEmpty, !isExporting else { return }
        let panel = NSOpenPanel()
        panel.title = mode == .copy ? "Copy to Folder" : "Move to Folder"
        panel.prompt = mode == .copy ? "Copy" : "Move"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let folderURL = folderURL {
            panel.directoryURL = folderURL
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let items = targets.map { ExportItem(photo: $0, rating: rating(of: $0), label: label(of: $0)) }
        isExporting = true
        exportProgress = 0
        statusMessage = "\(mode == .copy ? "Copying" : "Moving") \(items.count) photos to \(destination.lastPathComponent)…"
        Task {
            var movedIDs = Set<String>()
            var donePhotos = 0
            var fileCount = 0
            var skipped = 0
            var failed = 0
            for (index, item) in items.enumerated() {
                let result = await Task.detached(priority: .userInitiated) { () -> (primary: URL?, files: Int, skipped: Int, failed: Int, moved: Bool) in
                    Self.exportOne(item: item, destination: destination, mode: mode,
                                   includeSidecars: true, writeXMP: false)
                }.value
                if result.primary != nil {
                    donePhotos += 1
                    if result.moved { movedIDs.insert(item.photo.id) }
                }
                fileCount += result.files
                skipped += result.skipped
                failed += result.failed
                exportProgress = Double(index + 1) / Double(items.count)
            }
            if mode == .move && !movedIDs.isEmpty {
                photos = photos.filter { !movedIDs.contains($0.id) }
                statuses = statuses.filter { !movedIDs.contains($0.key) }
                ratings = ratings.filter { !movedIDs.contains($0.key) }
                labels = labels.filter { !movedIDs.contains($0.key) }
                groupSelection = groupSelection.filter { !movedIDs.contains($0) }
                undoStack = []
                redoStack = []
                ensureCurrentVisible()
            }
            isExporting = false
            exportProgress = 0
            lastExportURL = destination
            var message = "\(mode == .copy ? "Copied" : "Moved") \(donePhotos) photos (\(fileCount) files) to \(destination.lastPathComponent)"
            if skipped > 0 { message += " · \(skipped) already there, skipped" }
            if failed > 0 { message += " · \(failed) failed" }
            statusMessage = message
            saveSession()
        }
    }

    func revealExport() {
        guard let lastExportURL = lastExportURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastExportURL])
    }

    // MARK: Send to Lightroom

    func sendSelectedToLightroom() {
        let picks = exportPhotos
        guard !picks.isEmpty else {
            statusMessage = "Nothing to send. Select photos with Space or rate them first."
            return
        }
        sendToLightroom(urls: picks.map { $0.url })
    }

    func sendToLightroom(urls: [URL]) {
        guard !urls.isEmpty else { return }
        let bundleIDs = ["com.adobe.LightroomClassic7", "com.adobe.lightroomCC"]
        var appURL: URL?
        var appName = "Lightroom"
        for bundleID in bundleIDs {
            if let found = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                appURL = found
                appName = bundleID.contains("Classic") ? "Lightroom Classic" : "Lightroom"
                break
            }
        }
        guard let lightroomURL = appURL else {
            statusMessage = "Lightroom was not found on this Mac. Export to a folder and import it manually."
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(urls, withApplicationAt: lightroomURL, configuration: configuration) { _, _ in }
        statusMessage = "Sent \(urls.count) photos to \(appName). Finish the import there."
    }

    // MARK: Session (marks survive closing the app, per folder)

    private var sessionFileURL: URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                     in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("RAWPicker", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("session.json")
    }

    /// One marks file per folder, named by a stable hash of the folder path,
    /// so opening another folder never overwrites this folder's selections.
    private func sessionFileURL(for folder: URL) -> URL? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                     in: .userDomainMask).first else { return nil }
        let dir = support.appendingPathComponent("RAWPicker/sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var hash: UInt64 = 5381
        for byte in folder.standardizedFileURL.path.utf8 {
            hash = hash &* 33 &+ UInt64(byte)
        }
        return dir.appendingPathComponent(String(hash, radix: 16) + ".json")
    }

    private func loadSession(for folder: URL) -> Session? {
        if let file = sessionFileURL(for: folder),
           let data = try? Data(contentsOf: file),
           let session = try? JSONDecoder().decode(Session.self, from: data),
           URL(fileURLWithPath: session.folderPath).standardizedFileURL.path == folder.standardizedFileURL.path {
            return session
        }
        // Sessions saved by v0.1.0 live in the single legacy file.
        if let file = sessionFileURL,
           let data = try? Data(contentsOf: file),
           let session = try? JSONDecoder().decode(Session.self, from: data),
           URL(fileURLWithPath: session.folderPath).standardizedFileURL.path == folder.standardizedFileURL.path {
            return session
        }
        return nil
    }

    private func saveSession() {
        guard let folder = folderURL else { return }
        let session = Session(
            folderPath: folder.path,
            includeSubfolders: includeSubfolders,
            statuses: statuses.mapValues { $0.rawValue },
            currentID: currentID,
            filter: filter.rawValue,
            ratings: ratings,
            labels: labels.mapValues { $0.rawValue },
            sortOrder: sortOrder.rawValue
        )
        guard let data = try? JSONEncoder().encode(session) else { return }
        // Per-folder archive, plus the legacy file as "last opened folder"
        // so relaunching still reopens where the user left off.
        if let file = sessionFileURL(for: folder) {
            try? data.write(to: file, options: .atomic)
        }
        if let file = sessionFileURL {
            try? data.write(to: file, options: .atomic)
        }
    }

    func restoreSession() {
        guard let file = sessionFileURL,
              let data = try? Data(contentsOf: file),
              let session = try? JSONDecoder().decode(Session.self, from: data) else { return }
        let folder = URL(fileURLWithPath: session.folderPath)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        openFolder(folder)
    }
}

// MARK: - Views

struct ContentView: View {
    @EnvironmentObject var state: AppState
    @State private var keyMonitor: Any?
    @State private var pendingClear: ClearKind = .marks
    @State private var showClearConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(spacing: 0) {
                if state.showSidebar {
                    sidebar
                    Divider()
                }
                mainArea
            }
            Divider()
            statusBar
        }
        .frame(minWidth: 1180, minHeight: 740)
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
        .sheet(isPresented: $state.showExportSheet) {
            ExportSheet().environmentObject(state)
        }
        .sheet(isPresented: $state.showHelpSheet) {
            HelpSheet()
        }
        .alert(Text(state.pendingTrashIsRejected ? "Move rejected photos to Trash?" : "Move to Trash?"),
               isPresented: $state.showTrashConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Move to Trash", role: .destructive) {
                if state.pendingTrashIsRejected {
                    state.trashRejected()
                } else {
                    state.trashPhotos(state.pendingTrashPhotos)
                }
            }
        } message: {
            Text("\(state.pendingTrashPhotos.count) photos and their sidecars will be moved to the Trash. You can restore them from there.")
        }
    }

    private var clearConfirmMessage: String {
        switch pendingClear {
        case .marks:
            return "Selection and rejected marks on \(state.markedCount) photos will be cleared. Stars and labels stay. You can undo with ⌘Z."
        case .ratings:
            return "Star ratings on \(state.ratedCount) photos will be cleared. Marks and labels stay. You can undo with ⌘Z."
        case .labels:
            return "Colour labels on \(state.labelledCount) photos will be cleared. Marks and stars stay. You can undo with ⌘Z."
        case .everything:
            return "All marks, star ratings and colour labels in this folder will be cleared. You can undo with ⌘Z."
        }
    }

    @ViewBuilder
    private var mainArea: some View {
        VStack(spacing: 0) {
            if state.gridMode {
                gridView
            } else {
                preview
                if state.showFilmstrip {
                    Divider()
                    filmstrip
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button {
                state.showSidebar.toggle()
            } label: {
                Image(systemName: "sidebar.left")
            }
            .help("Show/hide folders (⌘B)")

            VStack(alignment: .leading, spacing: 0) {
                Text("Raw Picker")
                    .font(.headline)
                Text("ROCK STUDIO")
                    .font(.system(size: 8, weight: .semibold))
                    .tracking(1.6)
                    .foregroundColor(.secondary)
            }
            Text("v0.2.2")
                .font(.caption)
                .foregroundColor(.secondary)
            Button("Open Folder…") { state.openFolderPanel() }
            if let folder = state.folderURL {
                Text("\(folder.lastPathComponent) · \(state.photos.count) photos")
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()

            Image(systemName: "photo")
                .foregroundColor(.secondary)
                .help("Filmstrip size ([ and ])")
            Slider(value: $state.filmstripSize, in: 64...240)
                .frame(width: 110)
                .help("Filmstrip size ([ and ])")
            Button {
                state.showFilmstrip.toggle()
            } label: {
                Image(systemName: state.showFilmstrip ? "rectangle.bottomthird.inset.filled" : "rectangle")
            }
            .help("Show/hide filmstrip")

            Toggle("Subfolders", isOn: $state.includeSubfolders)
                .toggleStyle(.checkbox)
                .disabled(state.folderURL == nil)

            Menu {
                Picker("Sort", selection: $state.sortOrder) {
                    ForEach(SortOrder.allCases, id: \.self) { order in
                        Text("Sort by \(order.rawValue)").tag(order)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .help("Sort by name or date")

            Menu {
                Picker("Filter", selection: $state.filter) {
                    ForEach(PhotoFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
            } label: {
                Text(state.filter.rawValue)
            }
            .help("Filter (F cycles)")

            Button {
                state.compareMode.toggle()
            } label: {
                Image(systemName: "rectangle.split.2x1")
                    .foregroundColor(state.compareMode ? .green : .primary)
            }
            .help("Compare with next photo (C)")

            Button {
                state.gridMode.toggle()
            } label: {
                Image(systemName: "square.grid.3x3")
                    .foregroundColor(state.gridMode ? .green : .primary)
            }
            .help("Grid view (G)")

            Button {
                NSApp.keyWindow?.toggleFullScreen(nil)
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
            }
            .help("Full screen")

            Button {
                state.showHelpSheet = true
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .help("Keyboard shortcuts (?)")

            if state.isExporting || state.isScanning {
                ProgressView().controlSize(.small)
            }
            Menu {
                Button("Clear Selection Marks (\(state.markedCount))") {
                    pendingClear = .marks
                    showClearConfirm = true
                }
                .disabled(state.markedCount == 0)
                Button("Clear Ratings (\(state.ratedCount))") {
                    pendingClear = .ratings
                    showClearConfirm = true
                }
                .disabled(state.ratedCount == 0)
                Button("Clear Labels (\(state.labelledCount))") {
                    pendingClear = .labels
                    showClearConfirm = true
                }
                .disabled(state.labelledCount == 0)
                Divider()
                Button("Clear Everything") {
                    pendingClear = .everything
                    showClearConfirm = true
                }
                .disabled(state.markedCount == 0 && state.ratedCount == 0 && state.labelledCount == 0)
            } label: {
                Text("Clear All Marks…")
            }
            .help("Clear marks, ratings or labels for the whole folder (undoable)")
            .disabled(state.folderURL == nil || state.isExporting)

            Button("Export (\(state.exportPhotos.count))") { state.showExportSheet = true }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(state.folderURL == nil || state.isExporting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .alert(Text("\(pendingClear.title)?"), isPresented: $showClearConfirm) {
            Button("Cancel", role: .cancel) { }
            Button(pendingClear.title, role: .destructive) { state.clearAll(pendingClear) }
        } message: {
            Text(clearConfirmMessage)
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("FOLDERS")
                .font(.caption.bold())
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(state.sidebarFolders) { entry in
                        folderRow(entry: entry,
                                  isRoot: entry.url.standardizedFileURL.path == state.folderURL?.standardizedFileURL.path)
                    }

                    if !state.recentFolders.isEmpty {
                        Text("RECENT")
                            .font(.caption.bold())
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.top, 14)
                            .padding(.bottom, 4)
                        ForEach(state.recentFolders, id: \.path) { url in
                            Button {
                                state.openFolder(url)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "clock")
                                        .foregroundColor(.secondary)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(url.lastPathComponent)
                                            .lineLimit(1)
                                        Text(url.deletingLastPathComponent().path)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.bottom, 10)
            }
        }
        .frame(width: 230)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12))
    }

    private func folderRow(entry: FolderEntry, isRoot: Bool) -> some View {
        Button {
            if !isRoot { state.openFolder(entry.url) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isRoot ? "folder.fill" : "folder")
                    .foregroundColor(isRoot ? .green : .secondary)
                Text(entry.name)
                    .fontWeight(isRoot ? .semibold : .regular)
                    .lineLimit(1)
                Spacer()
                Text("\(entry.photoCount)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isRoot ? Color.white.opacity(0.08) : Color.clear)
            .cornerRadius(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }

    // MARK: Preview / compare / grid

    @ViewBuilder
    private var preview: some View {
        if let photo = state.currentPhoto {
            if state.compareMode, let next = state.nextPhoto {
                HStack(spacing: 2) {
                    PreviewPane(photo: photo, isMain: true)
                    PreviewPane(photo: next, isMain: false)
                }
                .background(Color.black)
            } else {
                PreviewPane(photo: photo, isMain: true)
            }
        } else {
            ZStack {
                Color.black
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var gridView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: state.filmstripSize), spacing: 10)],
                          spacing: 10) {
                    ForEach(state.visiblePhotos) { photo in
                        ThumbnailView(photo: photo,
                                      status: state.status(of: photo),
                                      rating: state.rating(of: photo),
                                      label: state.label(of: photo),
                                      isCurrent: photo.id == state.currentPhoto?.id,
                                      isInGroup: state.groupSelection.contains(photo.id),
                                      width: state.filmstripSize)
                            .id(photo.id)
                            .onTapGesture { state.handlePhotoClick(photo) }
                            .onTapGesture(count: 2) {
                                let modifiers = NSEvent.modifierFlags
                                    .intersection(.deviceIndependentFlagsMask)
                                if !modifiers.contains(.command) && !modifiers.contains(.shift) {
                                    state.gridMode = false
                                }
                            }
                            .contextMenu { PhotoContextMenu(photo: photo) }
                    }
                }
                .padding(12)
            }
            .background(Color.black)
            .onChange(of: state.currentID) { newID in
                if let newID = newID {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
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
                                      rating: state.rating(of: photo),
                                      label: state.label(of: photo),
                                      isCurrent: photo.id == state.currentPhoto?.id,
                                      isInGroup: state.groupSelection.contains(photo.id),
                                      width: state.filmstripSize)
                            .id(photo.id)
                            .onTapGesture { state.handlePhotoClick(photo) }
                            .contextMenu { PhotoContextMenu(photo: photo) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .frame(height: state.filmstripSize * 0.65 + 42)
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
            if state.isExporting && state.exportProgress > 0 {
                ProgressView(value: state.exportProgress)
                    .frame(width: 140)
            }
            if state.lastExportURL != nil {
                Button("Reveal in Finder") { state.revealExport() }
                    .font(.caption)
            }
            if state.groupSelection.count > 1 {
                Text("\(state.groupSelection.count) photos in group · right-click to act on all · Esc clears")
                    .font(.caption.bold())
                    .foregroundColor(.cyan)
                    .lineLimit(1)
            }
            if state.rejectedCount > 0 {
                Button("Trash Rejected (\(state.rejectedCount))") {
                    state.pendingTrashPhotos = state.photos.filter { state.status(of: $0) == .rejected }
                    state.pendingTrashIsRejected = true
                    state.showTrashConfirm = true
                }
                    .font(.caption)
                    .disabled(state.isExporting)
            }
            Spacer()
            Text("Space Select · X Reject · 1-5 Stars · 6-9 Labels · Z Zoom · ⌘-click Group · Right-click Menu · ⌘Z Undo · ? Shortcuts")
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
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
        // While a sheet is open, let it handle the keyboard.
        if state.showExportSheet || state.showHelpSheet {
            return event
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || modifiers.contains(.option) || modifiers.contains(.control) {
            return event // let ⌘O / ⌘E / ⌘B / ⌘Z and friends through to the menus
        }
        if event.characters == "?" {
            state.showHelpSheet = true
            return nil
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
            state.move(by: state.gridMode ? -6 : -1)
            return nil
        case 125: // Down arrow
            state.move(by: state.gridMode ? 6 : 1)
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
            if !state.groupSelection.isEmpty {
                state.clearGroup()
                return nil
            }
            if state.zoomScale > 0 {
                state.zoomReset()
                return nil
            }
            if state.compareMode {
                state.compareMode = false
                return nil
            }
            if state.gridMode {
                state.gridMode = false
                return nil
            }
            return event
        default:
            break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "x":
            state.toggleRejected()
            return nil
        case "z":
            if modifiers.contains(.shift) {
                state.zoomStepDown()
            } else {
                state.zoomStepUp()
            }
            return nil
        case "f":
            state.cycleFilter()
            return nil
        case "c":
            state.compareMode.toggle()
            return nil
        case "g":
            state.gridMode.toggle()
            return nil
        case "i":
            state.showEXIF.toggle()
            return nil
        case "[":
            state.adjustFilmstrip(by: -14)
            return nil
        case "]":
            state.adjustFilmstrip(by: 14)
            return nil
        case "0", "1", "2", "3", "4", "5":
            let value = Int(event.charactersIgnoringModifiers ?? "0") ?? 0
            state.setRating(value)
            return nil
        case "6":
            state.toggleLabel(.red)
            return nil
        case "7":
            state.toggleLabel(.yellow)
            return nil
        case "8":
            state.toggleLabel(.green)
            return nil
        case "9":
            state.toggleLabel(.blue)
            return nil
        default:
            return event
        }
    }
}

// MARK: - Preview pane (single or one side of compare)

struct PreviewPane: View {
    @EnvironmentObject var state: AppState
    let photo: Photo
    let isMain: Bool

    @State private var previewImage: NSImage?
    @State private var fullImage: NSImage?
    @State private var info: PhotoInfo?
    @State private var isLoadingFull = false
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero
    @State private var pinchBaseScale: Double?

    private var needsFullResolution: Bool { state.zoomScale > 0.5 }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if let image = displayImage {
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: displaySize(in: geometry.size, image: image).width,
                               height: displaySize(in: geometry.size, image: image).height)
                        .offset(panOffset)
                        .animation(.easeInOut(duration: 0.25), value: state.zoomScale)
                } else {
                    ProgressView()
                }

                overlay
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { value in
                        guard state.zoomScale > 0 else { return }
                        panOffset = CGSize(width: dragStartOffset.width + value.translation.width,
                                           height: dragStartOffset.height + value.translation.height)
                    }
                    .onEnded { _ in
                        dragStartOffset = panOffset
                    }
            )
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        if pinchBaseScale == nil {
                            pinchBaseScale = state.zoomScale > 0
                                ? state.zoomScale
                                : fitScale(in: geometry.size)
                        }
                        if let base = pinchBaseScale {
                            state.zoomScale = min(max(base * Double(value), 0.05), 2.0)
                        }
                    }
                    .onEnded { _ in
                        pinchBaseScale = nil
                        if state.zoomScale < 0.08 {
                            state.zoomReset()
                            panOffset = .zero
                            dragStartOffset = .zero
                        }
                    }
            )
            .onTapGesture(count: 2) {
                state.zoomStepUp()
                if state.zoomScale == 0 {
                    panOffset = .zero
                    dragStartOffset = .zero
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.cyan, lineWidth: state.groupSelection.contains(photo.id) ? 3 : 0)
                    .padding(2)
                    .allowsHitTesting(false)
            )
            .contextMenu { PhotoContextMenu(photo: photo) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: photo.id) { await loadPreview() }
        .task(id: "\(photo.id)|\(needsFullResolution)") { await loadFullIfNeeded() }
        .onChange(of: state.zoomScale) { newScale in
            if newScale == 0 {
                panOffset = .zero
                dragStartOffset = .zero
            }
        }
    }

    private var displayImage: NSImage? {
        if needsFullResolution, let fullImage = fullImage {
            return fullImage
        }
        return previewImage
    }

    /// Size in points for the current zoom: Fit, or % of original pixels.
    private func displaySize(in container: CGSize, image: NSImage) -> CGSize {
        let pixelWidth = Double(info?.pixelWidth ?? 0)
        let pixelHeight = Double(info?.pixelHeight ?? 0)
        let imageWidth = pixelWidth > 0 ? pixelWidth : Double(image.size.width)
        let imageHeight = pixelHeight > 0 ? pixelHeight : Double(image.size.height)
        guard imageWidth > 0, imageHeight > 0 else { return container }

        if state.zoomScale <= 0 {
            let scale = min(Double(container.width) / imageWidth,
                            Double(container.height) / imageHeight)
            return CGSize(width: imageWidth * scale, height: imageHeight * scale)
        }
        let backing = Double(NSScreen.main?.backingScaleFactor ?? 2)
        return CGSize(width: imageWidth * state.zoomScale / backing,
                      height: imageHeight * state.zoomScale / backing)
    }

    private func fitScale(in container: CGSize) -> Double {
        let pixelWidth = Double(info?.pixelWidth ?? 0)
        guard pixelWidth > 0 else { return 0.25 }
        let backing = Double(NSScreen.main?.backingScaleFactor ?? 2)
        return Double(container.width) * backing / pixelWidth
    }

    @ViewBuilder
    private var overlay: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(photoLabel)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(6)
                    if state.showEXIF, let info = info, !info.exifText.isEmpty {
                        Text(info.exifText)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .cornerRadius(6)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    statusBadge
                    if state.rating(of: photo) > 0 {
                        Text(String(repeating: "★", count: state.rating(of: photo)))
                            .font(.caption)
                            .foregroundColor(.yellow)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .cornerRadius(6)
                    }
                }
            }
            Spacer()
            HStack {
                if isLoadingFull {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Loading full resolution…")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.55))
                    .cornerRadius(6)
                }
                Spacer()
                if isMain {
                    Text(state.zoomScale <= 0 ? "Fit · Z to zoom" : "\(state.zoomLabel) · Z / Shift+Z · Esc Fit")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(6)
                }
            }
        }
        .padding(12)
    }

    private var photoLabel: String {
        if state.compareMode {
            return isMain ? "\(photo.name) · current" : "\(photo.name) · next"
        }
        let visible = state.visiblePhotos
        let position = (state.currentVisibleIndex ?? 0) + 1
        return "\(photo.name) · \(position) / \(visible.count)"
    }

    @ViewBuilder
    private var statusBadge: some View {
        HStack(spacing: 6) {
            if state.label(of: photo) != ColourLabel.none {
                Circle()
                    .fill(state.label(of: photo).color)
                    .frame(width: 12, height: 12)
            }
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
    }

    private func loadPreview() async {
        fullImage = nil
        info = nil
        async let loadedInfo = ImageLoader.shared.info(url: photo.url)
        let loadedPreview = await ImageLoader.shared.image(url: photo.url, maxPixel: 1600)
        let loadedPhotoInfo = await loadedInfo
        guard !Task.isCancelled else { return }
        previewImage = loadedPreview
        info = loadedPhotoInfo
        guard isMain else { return }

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

    private func loadFullIfNeeded() async {
        guard needsFullResolution else { return }
        isLoadingFull = true
        // Slow path, only past 50% zoom: decode the full RAW for a focus check.
        let image = await ImageLoader.shared.image(url: photo.url, maxPixel: 9000, always: true)
        if !Task.isCancelled {
            fullImage = image
        }
        isLoadingFull = false
    }
}

// MARK: - Thumbnail

struct ThumbnailView: View {
    let photo: Photo
    let status: PhotoStatus
    let rating: Int
    let label: ColourLabel
    let isCurrent: Bool
    var isInGroup: Bool = false
    let width: Double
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
                .frame(width: width, height: width * 0.65)
                .clipped()
                .cornerRadius(6)
                .opacity(status == .rejected ? 0.45 : 1)

                VStack(alignment: .trailing, spacing: 3) {
                    if status == .selected {
                        badge(symbol: "✓", background: .green,
                              foreground: Color(red: 0.02, green: 0.17, blue: 0.07))
                    } else if status == .rejected {
                        badge(symbol: "✕", background: .red, foreground: .white)
                    }
                    if label != ColourLabel.none {
                        Circle()
                            .fill(label.color)
                            .frame(width: 11, height: 11)
                            .padding(.trailing, 4)
                    }
                }

            }
            .overlay(alignment: .bottomLeading) {
                if rating > 0 {
                    Text(String(repeating: "★", count: rating))
                        .font(.system(size: 10))
                        .foregroundColor(.yellow)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.55))
                        .cornerRadius(4)
                        .padding(4)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(borderColor, lineWidth: isCurrent || isInGroup ? 3 : 2)
            )

            Text(photo.name)
                .font(.system(size: 10))
                .foregroundColor(isInGroup ? .cyan : (isCurrent ? .primary : .secondary))
                .lineLimit(1)
                .frame(width: width)
        }
        .task(id: photo.id) {
            let loaded = await ImageLoader.shared.image(url: photo.url, maxPixel: 420)
            if !Task.isCancelled {
                image = loaded
            }
        }
    }

    private var borderColor: Color {
        if isInGroup { return .cyan }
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

// MARK: - Right-click menu (single photo or Cmd/Shift-click group)

struct PhotoContextMenu: View {
    @EnvironmentObject var state: AppState
    let photo: Photo

    private var targets: [Photo] { state.contextTargets(for: photo) }

    var body: some View {
        if targets.count > 1 {
            Text("\(targets.count) photos in group")
            Divider()
        }
        Button("Mark Selected") {
            state.batchUpdate(state.prepareContextAction(for: photo), mark: .selected)
        }
        Button("Mark Rejected") {
            state.batchUpdate(state.prepareContextAction(for: photo), mark: .rejected)
        }
        Button("Clear Mark") {
            state.batchUpdate(state.prepareContextAction(for: photo), mark: PhotoStatus.none)
        }
        Menu("Set Rating") {
            ForEach(0...5, id: \.self) { value in
                Button(value == 0 ? "No Stars" : String(repeating: "★", count: value)) {
                    state.batchUpdate(state.prepareContextAction(for: photo), rating: value)
                }
            }
        }
        Menu("Set Label") {
            ForEach(ColourLabel.allCases, id: \.self) { label in
                Button(label.displayName) {
                    state.batchUpdate(state.prepareContextAction(for: photo), label: label)
                }
            }
        }
        Divider()
        Button("Copy") {
            state.copyFilesToClipboard(state.prepareContextAction(for: photo))
        }
        Button("Copy to Folder…") {
            state.copyOrMoveToFolder(state.prepareContextAction(for: photo), mode: .copy)
        }
        Button("Move to Folder…") {
            state.copyOrMoveToFolder(state.prepareContextAction(for: photo), mode: .move)
        }
        Button("Send to Lightroom") {
            let targets = state.prepareContextAction(for: photo)
            state.sendToLightroom(urls: targets.map { $0.url })
        }
        Button("Reveal in Finder") {
            state.revealInFinder(state.prepareContextAction(for: photo))
        }
        Divider()
        Button("Move to Trash…", role: .destructive) {
            state.pendingTrashPhotos = state.prepareContextAction(for: photo)
            state.pendingTrashIsRejected = false
            state.showTrashConfirm = true
        }
    }
}

// MARK: - Export sheet

struct ExportSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var showMoveConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export Photos")
                .font(.title3.bold())

            VStack(alignment: .leading, spacing: 8) {
                Text("Which photos")
                    .font(.headline)
                Picker("", selection: $state.exportSource) {
                    ForEach(ExportSource.allCases, id: \.self) { source in
                        Text(source.rawValue).tag(source)
                    }
                }
                .pickerStyle(.radioGroup)
                if state.exportSource != .selected {
                    Stepper("Minimum stars: \(state.exportMinStars)",
                            value: $state.exportMinStars, in: 1...5)
                }
                Text("\(state.exportPhotos.count) photos will be exported.")
                    .foregroundColor(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Copy or move")
                    .font(.headline)
                Picker("", selection: $state.exportMode) {
                    ForEach(ExportMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
                if state.exportMode == .move {
                    Text("Move takes the originals out of the current folder.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Destination folder")
                    .font(.headline)
                HStack(spacing: 10) {
                    Text(state.exportDestinationURL?.path ?? "No folder chosen")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Choose…") { state.chooseExportDestination() }
                }
                Text("You can create a new folder in the chooser. The folder is remembered for next time.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Include JPG / XMP sidecars", isOn: $state.exportIncludeSidecars)
                Toggle("Write stars and colour label to XMP (for Lightroom)", isOn: $state.exportWriteXMP)
                Toggle("Send to Lightroom after export", isOn: $state.exportSendToLightroom)
            }

            HStack(spacing: 10) {
                Button("Send Selected to Lightroom") {
                    dismiss()
                    state.sendSelectedToLightroom()
                }
                .disabled(state.exportPhotos.isEmpty)
                Spacer()
                Button("Cancel") { dismiss() }
                Button(state.exportMode == .copy ? "Copy Photos" : "Move Photos") {
                    if state.exportMode == .move {
                        showMoveConfirm = true
                    } else {
                        state.performExport()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(state.exportPhotos.isEmpty || state.isExporting)
            }
        }
        .padding(20)
        .frame(width: 520)
        .alert("Move \(state.exportPhotos.count) photos?", isPresented: $showMoveConfirm) {
            Button("Cancel", role: .cancel) { }
            Button("Move", role: .destructive) { state.performExport() }
        } message: {
            Text("The original files will be moved to \(state.exportDestinationURL?.lastPathComponent ?? "the destination folder") and removed from this folder's list.")
        }
    }
}

// MARK: - Shortcuts help

struct HelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let shortcuts: [(String, String)] = [
        ("← → ↑ ↓", "Navigate photos"),
        ("Space", "Select / deselect and advance"),
        ("X", "Reject / un-reject and advance"),
        ("1 – 5", "Star rating and advance"),
        ("0", "Clear star rating"),
        ("6 / 7 / 8 / 9", "Red / yellow / green / blue label"),
        ("Z / Shift+Z", "Zoom in / out (Fit, 25%, 50%, 100%)"),
        ("Esc", "Clear group / zoom back to Fit / leave compare or grid"),
        ("⌘-click", "Add / remove photo from group (filmstrip or grid)"),
        ("Shift-click", "Select a range as a group"),
        ("Right-click", "Menu: mark, rate, label, copy, move, trash, Lightroom"),
        ("Pinch / drag", "Continuous zoom / pan while zoomed"),
        ("Double-click", "Cycle zoom"),
        ("C", "Compare with next photo"),
        ("G", "Grid view"),
        ("I", "Show / hide EXIF info"),
        ("F", "Cycle filter"),
        ("[ ]", "Filmstrip smaller / bigger"),
        ("⌘B", "Show / hide folders sidebar"),
        ("⌘O", "Open folder"),
        ("⌘E", "Export"),
        ("⌘Z / Shift+⌘Z", "Undo / redo marks, stars, labels"),
        ("Page Up / Down", "Jump 10 photos"),
        ("Home / End", "First / last photo"),
        ("?", "This shortcuts list")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Raw Picker - Rock Studio")
                    .font(.title3.bold())
                Text("Keyboard Shortcuts")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(shortcuts.indices, id: \.self) { index in
                        HStack(spacing: 14) {
                            Text(shortcuts[index].0)
                                .font(.system(.body, design: .monospaced))
                                .frame(width: 150, alignment: .leading)
                            Text(shortcuts[index].1)
                                .foregroundColor(.secondary)
                            Spacer()
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480, height: 560)
    }
}

// MARK: - App

@main
struct RAWPickerApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup("Raw Picker - Rock Studio") {
            ContentView()
                .environmentObject(state)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Raw Picker - Rock Studio") { showAboutPanel() }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open Folder…") { state.openFolderPanel() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Export…") { state.showExportSheet = true }
                    .keyboardShortcut("e", modifiers: .command)
                Button("Show/Hide Folders") { state.showSidebar.toggle() }
                    .keyboardShortcut("b", modifiers: .command)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { state.undo() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!state.canUndo)
                Button("Redo") { state.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!state.canRedo)
            }
        }
    }

    private func showAboutPanel() {
        let credits = NSAttributedString(
            string: "by Rock Studio",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Raw Picker - Rock Studio",
            .applicationVersion: "0.2.2",
            .credits: credits,
            .copyright: "© 2026 Rock Studio"
        ])
    }
}
