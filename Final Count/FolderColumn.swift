//
//  FolderColumn.swift
//  Final Count
//

import Foundation
import AppKit
import Combine

// Owns the columns and re-publishes whenever ANY column changes, so the whole
// view tree re-renders together. Without this, a ColumnView only observes its own
// column and shows stale comparison results when a sibling column reloads.
@MainActor
class FolderStore: ObservableObject {
    @Published private(set) var columns: [FolderColumn] = []
    private var cancellables: [UUID: AnyCancellable] = [:]
    /// Scan options shared by every column, so all sides of a comparison are
    /// always counted the same way.
    var scanSettings = ScanSettings() {
        didSet { columns.forEach { $0.scanSettings = scanSettings } }
    }

    private static let savedColumnsKey = "savedColumns"
    private let defaults: UserDefaults
    private var driveWatchers: Set<AnyCancellable> = []
    private var driveCheck: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            center.publisher(for: name)
                .sink { [weak self] note in
                    // An ejected volume can still be listed when this arrives,
                    // so drop the one the notification names.
                    let url = note.name == NSWorkspace.didUnmountNotification
                        ? note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL : nil
                    let ejected = url?.path
                    Task { @MainActor in self?.checkDrives(ignoring: ejected) }
                }
                .store(in: &driveWatchers)
        }
        // A safety net for anything missed while the app was in the background.
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.checkDrives() } }
            .store(in: &driveWatchers)
    }

    /// Brings back the folders from last time, padded with empty columns. A folder
    /// whose drive isn't connected returns as an offline column.
    func restore(minimumCount: Int) {
        guard columns.isEmpty else { return }
        let saved = defaults.data(forKey: Self.savedColumnsKey)
            .flatMap { try? JSONDecoder().decode([SavedLocation].self, from: $0) } ?? []
        for location in saved {
            let col = FolderColumn()
            add(col)
            col.restore(location)
        }
        while columns.count < minimumCount { add(FolderColumn()) }
        save()
    }

    private func save() {
        let locations = columns.compactMap(\.location)
        defaults.set(try? JSONEncoder().encode(locations), forKey: Self.savedColumnsKey)
    }

    /// Lists the drives off the main thread, since a network share that stopped
    /// responding can stall that. Checks run one at a time, so an older list
    /// never overrides a newer one.
    private func checkDrives(ignoring ejected: String? = nil) {
        let previous = driveCheck
        driveCheck = Task {
            await previous?.value
            let volumes = await Task.detached(priority: .userInitiated) { MountedVolume.all() }.value
            drivesChanged(volumes.filter { $0.path != ejected })
        }
    }

    /// A volume was mounted, ejected or renamed. Only columns it affects are
    /// re-scanned, so plugging in one drive doesn't restart the others.
    func drivesChanged(_ volumes: [MountedVolume]) {
        for col in columns {
            guard let location = col.location, volumeRoot(of: location.path) != nil else { continue }
            switch location.availability(in: volumes) {
            case .available(let path):
                if col.isOffline || col.loadError != nil || path != location.path { col.rescan() }
            case .offline(let otherDrive):
                if !col.isOffline { col.markOffline(otherDriveWithSameName: otherDrive) }
            }
        }
    }

    func add(_ col: FolderColumn) {
        col.scanSettings = scanSettings
        cancellables[col.id] = col.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        col.onLocationChange = { [weak self] in self?.save() }
        columns.append(col)
        save()
    }

    func remove(id: UUID) {
        cancellables[id] = nil
        columns.first { $0.id == id }?.releaseAccess()
        columns.removeAll { $0.id == id }
        save()
    }

    /// Starts fresh: forgets every folder and goes back to empty columns.
    func clearAll(leaving count: Int) {
        columns.forEach { $0.releaseAccess() }
        cancellables.removeAll()
        columns = []
        for _ in 0..<count { add(FolderColumn()) }
        save()
    }
}

// MARK: - Drives

/// A mounted volume, as far as finding a saved folder again is concerned.
struct MountedVolume: Equatable, Sendable {
    let path: String
    let uuid: String?

    static func all() -> [MountedVolume] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? []
        return urls.map {
            MountedVolume(path: $0.path,
                          uuid: (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString)
        }
    }
}

/// The mount point of the external or network volume a path is on
/// ("/Volumes/Backup"); nil for the startup disk, which can't be ejected.
func volumeRoot(of path: String) -> String? {
    let parts = path.split(separator: "/")
    guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
    return "/Volumes/" + parts[1]
}

/// A column's folder, remembered so it can be found again after its drive is
/// reconnected or the app relaunches.
struct SavedLocation: Codable, Equatable, Sendable {
    var path: String
    /// Tells the drive apart from another one that has the same name.
    var volumeUUID: String?
    /// Security-scoped bookmark: what lets the sandbox reopen the folder later.
    var bookmark: Data?
    /// Remembered so the icon is still right while the drive is disconnected.
    var kind: LocationKind?

    enum Availability: Equatable, Sendable {
        /// The drive is connected. The path differs from the saved one if the
        /// drive mounted under another name.
        case available(path: String)
        case offline(otherDriveWithSameName: Bool)
    }

    var driveName: String? {
        volumeRoot(of: path).map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    func availability(in volumes: [MountedVolume]) -> Availability {
        guard let root = volumeRoot(of: path) else { return .available(path: path) }
        let atRoot = volumes.first { $0.path == root }
        guard let volumeUUID else {
            return atRoot == nil ? .offline(otherDriveWithSameName: false) : .available(path: path)
        }
        // The saved mount point first, so cloned drives sharing a UUID don't swap.
        if let atRoot, atRoot.uuid == nil || atRoot.uuid == volumeUUID { return .available(path: path) }
        if let moved = volumes.first(where: { $0.uuid == volumeUUID }) {
            return .available(path: moved.path + path.dropFirst(root.count))
        }
        return .offline(otherDriveWithSameName: atRoot != nil)
    }

    static func capture(_ url: URL) -> SavedLocation {
        let values = try? url.resourceValues(forKeys: LocationKind.resourceKeys.union([.volumeUUIDStringKey]))
        return SavedLocation(
            path: url.path,
            volumeUUID: volumeRoot(of: url.path) == nil ? nil : values?.volumeUUIDString,
            bookmark: try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                            includingResourceValuesForKeys: nil, relativeTo: nil),
            kind: LocationKind(path: url.path, values: values))
    }

    /// The bookmark's URL, but only while it still leads to `target`. A bookmark
    /// follows a folder that was moved, even into the Trash, and a column must
    /// not silently compare that instead.
    func scopedURL(for target: String) -> (url: URL, isStale: Bool)? {
        guard let bookmark else { return nil }
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark,
                                 options: [.withSecurityScope, .withoutMounting, .withoutUI],
                                 relativeTo: nil, bookmarkDataIsStale: &isStale),
              url.resolvingSymlinksInPath().path
                == URL(fileURLWithPath: target).resolvingSymlinksInPath().path
        else { return nil }
        return (url, isStale)
    }
}

/// Why a column is sitting out of the comparison.
struct OfflineDrive: Equatable {
    let name: String
    /// A different drive is mounted under this one's name.
    let otherDriveWithSameName: Bool
}

/// How a folder is scanned. Applied identically at every depth and to every
/// column, so both sides of a comparison are always counted the same way.
struct ScanSettings: Equatable, Sendable {
    var includeHidden = false
    /// File and folder names to leave out of the scan. Names only (not paths);
    /// `*` and `?` wildcards, case-insensitive. Empty means a strict comparison.
    var ignoreNames: [String] = []

    var hasIgnoreRules: Bool { !ignoreNames.isEmpty }

    func ignores(_ name: String) -> Bool {
        ignoreNames.contains { fnmatch($0, name, FNM_CASEFOLD) == 0 }
    }
}

/// A one-click set of ignore patterns offered in the Ignore popover.
struct IgnorePreset: Identifiable {
    let id: String
    let title: String
    let patterns: [String]

    static let all: [IgnorePreset] = [
        IgnorePreset(id: "system", title: "System files",
                     patterns: [".DS_Store", "._*", "Thumbs.db", "desktop.ini"]),
        IgnorePreset(id: "captureone", title: "Capture One cache", patterns: ["Cache"]),
        IgnorePreset(id: "lightroom", title: "Lightroom previews", patterns: ["*.lrdata"]),
    ]
}

struct FileTypeCount: Identifiable {
    let id = UUID()
    let ext: String
    let count: Int
    let bytes: Int64

    var formattedSize: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    var formattedCount: String { count.formatted() }
}

struct LooseFile {
    let name: String
    let size: Int64
}

struct SubfolderInfo: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    let fileCount: Int
    let byteSize: Int64
    let subfolderCount: Int  // immediate subdirectories only
    // Order-independent digest of every name, kind, and size in the subtree, so
    // two folders with equal totals but a renamed or moved file still differ.
    // Built with a per-launch `Hasher` seed: only comparable within one run.
    var fingerprint: UInt64 = 0
    // True when some part of this folder's subtree couldn't be read (permissions,
    // an I/O error on an external drive). The counts above are then only a lower
    // bound, so an apparent match can't be trusted.
    var hadReadError: Bool = false
    // Synthetic row aggregating files that sit directly in the folder rather than
    // in a subfolder — without it, a folder of loose files renders as empty.
    var isLooseFilesRow: Bool = false
    // Breakdown by extension, populated only for loose-files rows (not recursed
    // into subfolder totals), sorted by count descending.
    var typeCounts: [FileTypeCount] = []
    // Every loose file's name and size (loose-files rows only), so a mismatch
    // can name the exact files that are missing or differ.
    var looseFiles: [LooseFile] = []

    var formattedSize: String { ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file) }
    var formattedCount: String { fileCount.formatted() }
    var formattedSubfolderCount: String { subfolderCount > 0 ? subfolderCount.formatted() : "—" }
}

// Shared so the row compares by name across columns like any real subfolder.
let looseFilesRowName = "Files (not in a subfolder)"

// Resource keys prefetched for every directory listing, so the follow-up
// `resourceValues` calls are served from cache.
private let scanResourceKeys: [URLResourceKey] = [
    .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey
]
private let scanResourceKeySet = Set(scanResourceKeys)

/// The kind of place a folder lives in, shown as an icon beside its name.
enum LocationKind: String, Codable, Sendable {
    case internalDrive, externalDrive, network

    static let resourceKeys: Set<URLResourceKey> = [
        .volumeIsLocalKey, .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey
    ]

    init(path: String, values: URLResourceValues?) {
        if values?.volumeIsLocal == false {
            self = .network
        } else if volumeRoot(of: path) == nil {
            self = .internalDrive
        } else {
            // A card in a built-in reader counts as internal but can be pulled
            // out, so it belongs with the external drives.
            let canLeave = values?.volumeIsEjectable == true || values?.volumeIsRemovable == true
            self = values?.volumeIsInternal == true && !canLeave ? .internalDrive : .externalDrive
        }
    }
}

/// Which folder on disk a column points to, independent of the path used to
/// reach it (aliases, symlinks, firmlinks, differing capitalization).
struct FolderIdentity: Equatable {
    let fileID: NSObject?
    let volumeID: NSObject?
    let volumeName: String?
    let kind: LocationKind
    let resolvedPath: String

    func isSameFolder(as other: FolderIdentity) -> Bool {
        if let a = fileID, let b = other.fileID {
            // File IDs are inode-based, so also require the same volume.
            let sameVolume = volumeID == nil || other.volumeID == nil
                || volumeID!.isEqual(other.volumeID!)
            return a.isEqual(b) && sameVolume
        }
        // Some network volumes don't vend file IDs; fall back to the real path.
        return resolvedPath == other.resolvedPath
    }

    func isSameVolume(as other: FolderIdentity) -> Bool {
        guard let a = volumeID, let b = other.volumeID else { return false }
        return a.isEqual(b)
    }
}

/// Groups of column indices (2+) that point at the same folder on disk.
func duplicateFolderGroups(_ ids: [FolderIdentity?]) -> [[Int]] {
    groupIndices(ids) { $0.isSameFolder(as: $1) }
}

/// Groups of column indices (2+) that are distinct folders on the same volume —
/// a copy that won't survive that drive failing. Duplicates count once.
func sameVolumeGroups(_ ids: [FolderIdentity?]) -> [[Int]] {
    let redundant = Set(duplicateFolderGroups(ids).flatMap { $0.dropFirst() })
    let pruned = ids.enumerated().map { redundant.contains($0.offset) ? nil : $0.element }
    return groupIndices(pruned) { $0.isSameVolume(as: $1) }
}

private func groupIndices(_ ids: [FolderIdentity?], _ same: (FolderIdentity, FolderIdentity) -> Bool) -> [[Int]] {
    var groups: [[Int]] = []
    var assigned = Set<Int>()
    for i in ids.indices where !assigned.contains(i) {
        guard let a = ids[i] else { continue }
        var group = [i]
        for j in ids.indices where j > i && !assigned.contains(j) {
            if let b = ids[j], same(a, b) {
                group.append(j)
                assigned.insert(j)
            }
        }
        if group.count > 1 { groups.append(group) }
    }
    return groups
}

/// "column 2" / "columns 1 and 3", from 0-based indices.
func columnList(_ indices: [Int]) -> String {
    let numbers = indices.map { String($0 + 1) }
    let joined = ListFormatter.localizedString(byJoining: numbers)
    return (numbers.count == 1 ? "column " : "columns ") + joined
}

/// True for folders (and packages), following a symlink to one; false for
/// plain files or unreadable items.
func isFolder(_ url: URL) -> Bool {
    (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
}

/// A column's lifecycle. `isLoading` implies a folder is chosen, so the cases
/// are mutually exclusive: no folder yet → scanning → readable, failed, or
/// offline until its drive comes back.
enum ScanPhase: Equatable {
    case empty
    case scanning
    case loaded
    case failed(String)
    case offline(OfflineDrive)
}

@MainActor
class FolderColumn: ObservableObject, Identifiable {
    let id = UUID()

    @Published var url: URL?
    @Published var subfolders: [SubfolderInfo] = []
    @Published var isLoading = false
    @Published var totalFiles: Int = 0
    @Published var totalBytes: Int64 = 0
    // Non-nil when the top-level folder couldn't be read (e.g. macOS denied access),
    // so the UI can distinguish an access failure from a genuinely empty folder.
    @Published var loadError: String?
    // Count of subfolders whose subtree was only partially readable. Their totals
    // are a lower bound, so the comparison flags them rather than calling a match.
    @Published var readErrorCount = 0
    // Bumped on every load so views can drop caches keyed to a particular scan.
    @Published private(set) var reloadCount = 0
    // Published ahead of the scan, so a folder picked twice is flagged at once.
    @Published private(set) var identity: FolderIdentity?
    var scanSettings = ScanSettings()
    // Entries skipped by the ignore rules in the last scan (an ignored folder
    // counts once), so the UI can say how much was left out.
    @Published var ignoredCount = 0

    var name: String { url?.lastPathComponent ?? "" }
    var path: String { url?.path ?? "" }

    /// Set while the folder's drive isn't connected. Stays set while a re-scan
    /// checks again, so a Refresh doesn't briefly pull the column back in.
    @Published private(set) var offline: OfflineDrive?
    var isOffline: Bool { offline != nil }
    private(set) var location: SavedLocation?
    /// Known from the saved location until (or unless) the drive can be asked.
    var volumeName: String? { identity?.volumeName ?? location?.driveName }
    var locationKind: LocationKind? { identity?.kind ?? location?.kind }
    var onLocationChange: (() -> Void)?
    private(set) var accessing: URL?

    /// Where this column is in its life, derived from the fields above so the
    /// view and the verdict switch on one value instead of re-testing
    /// `isLoading`, `url` and `loadError` in their own order.
    var phase: ScanPhase {
        if isLoading { return .scanning }
        guard url != nil else { return .empty }
        if let offline { return .offline(offline) }
        if let loadError { return .failed(loadError) }
        return .loaded
    }

    /// Points the column at a folder the user just picked or dropped.
    func load(from pickedURL: URL) {
        // Scan the real folder behind a symlink; listing the link itself fails.
        let newURL = pickedURL.resolvingSymlinksInPath()
        if newURL != url { identity = nil }
        url = newURL
        offline = nil
        location = SavedLocation.capture(newURL)
        onLocationChange?()
        scan()
    }

    /// Points the column at a folder remembered from an earlier launch.
    func restore(_ saved: SavedLocation) {
        location = saved
        url = URL(fileURLWithPath: saved.path, isDirectory: true)
        scan()
    }

    /// Scans the same folder again, first checking that its drive is connected.
    func rescan() { scan() }

    /// Takes the column out of the comparison because its drive isn't there.
    func markOffline(otherDriveWithSameName: Bool) {
        guard let location else { return }
        clearResults()
        reloadCount += 1  // discards any scan still running
        releaseAccess()
        identity = nil
        offline = OfflineDrive(name: location.driveName ?? "The drive",
                               otherDriveWithSameName: otherDriveWithSameName)
        isLoading = false
    }

    private func clearResults() {
        subfolders = []
        totalFiles = 0
        totalBytes = 0
        loadError = nil
        readErrorCount = 0
        ignoredCount = 0
    }

    func releaseAccess() {
        accessing?.stopAccessingSecurityScopedResource()
        accessing = nil
    }

    private func holdAccess(to scoped: URL?) {
        if let scoped, scoped.path == accessing?.path { return }
        releaseAccess()
        if let scoped, scoped.startAccessingSecurityScopedResource() { accessing = scoped }
    }

    private func scan() {
        guard let location else { return }
        clearResults()
        reloadCount += 1
        isLoading = offline == nil
        let generation = reloadCount
        let settings = scanSettings

        Task {
            let found = await Task.detached(priority: .userInitiated) {
                let availability = location.availability(in: MountedVolume.all())
                guard case .available(let path) = availability else {
                    return (availability, nil as (url: URL, isStale: Bool)?)
                }
                return (availability, location.scopedURL(for: path))
            }.value
            guard generation == self.reloadCount else { return }

            let scoped = found.1
            let path: String
            switch found.0 {
            case .offline(let otherDrive):
                self.markOffline(otherDriveWithSameName: otherDrive)
                return
            case .available(let found):
                path = found
            }
            self.offline = nil
            self.isLoading = true
            self.holdAccess(to: scoped?.url)
            if path != self.url?.path { self.url = URL(fileURLWithPath: path, isDirectory: true) }
            let folder = URL(fileURLWithPath: path, isDirectory: true)

            let id = await Task.detached(priority: .userInitiated) {
                FolderColumn.identify(folder)
            }.value
            guard generation == self.reloadCount else { return }
            self.identity = id

            let result = await Task.detached(priority: .userInitiated) {
                FolderColumn.analyzeDirectory(url: folder, settings: settings)
            }.value
            // A newer load (a different folder, or Refresh) started while this
            // scan ran. Its results win; applying these would show one folder's
            // path with another folder's numbers.
            guard generation == self.reloadCount else { return }
            if result.error != nil,
               case .offline(let otherDrive) = location.availability(in: MountedVolume.all()) {
                self.markOffline(otherDriveWithSameName: otherDrive)
                return
            }
            self.subfolders = result.subfolders
            self.totalFiles = result.totalFiles
            self.totalBytes = result.totalBytes
            self.readErrorCount = result.readErrors
            self.ignoredCount = result.ignored
            self.loadError = result.error
            self.isLoading = false

            // Keep the saved location usable: the drive may have mounted under
            // another name, or macOS may ask for a fresh bookmark.
            if result.error == nil,
               location.bookmark == nil || scoped?.isStale == true || path != location.path {
                var updated = SavedLocation.capture(folder)
                updated.bookmark = updated.bookmark ?? location.bookmark
                self.location = updated
                self.onLocationChange?()
            }
        }
    }

    func revealInFinder() {
        guard let url else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
    }

    // Public — used for lazy expansion of nested rows
    nonisolated static func loadChildren(at url: URL, settings: ScanSettings) -> [SubfolderInfo] {
        analyzeDirectory(url: url, settings: settings).subfolders
    }

    nonisolated static func identify(_ url: URL) -> FolderIdentity {
        var url = url
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: LocationKind.resourceKeys.union([
            .fileResourceIdentifierKey, .volumeIdentifierKey, .volumeLocalizedNameKey
        ]))
        return FolderIdentity(
            fileID: values?.fileResourceIdentifier as? NSObject,
            volumeID: values?.volumeIdentifier as? NSObject,
            volumeName: values?.volumeLocalizedName,
            kind: LocationKind(path: url.path, values: values),
            resolvedPath: url.standardizedFileURL.resolvingSymlinksInPath().path
        )
    }

    private nonisolated static func scanOptions(_ settings: ScanSettings) -> FileManager.DirectoryEnumerationOptions {
        settings.includeHidden ? [] : [.skipsHiddenFiles]
    }

    /// One entry's contribution to its parent's fingerprint. Names are
    /// canonicalized the same way folder rows are matched across columns.
    private nonisolated static func entryHash(_ name: String, isDirectory: Bool, _ value: UInt64) -> UInt64 {
        var h = Hasher()
        h.combine(canonicalFolderName(name))
        h.combine(isDirectory)
        h.combine(value)
        return UInt64(bitPattern: Int64(h.finalize()))
    }

    /// Scans one directory: `contentsOfDirectory` for the top level (so loose
    /// files can be split into their own row) and `walk` for each subfolder.
    ///
    /// Both the top level and `walk` share one traversal policy, so a folder's
    /// totals are identical whether it's the column root here or a nested row
    /// reached through expansion — the sum of a folder's child rows always
    /// equals its own total, at every level.
    private nonisolated static func analyzeDirectory(url: URL, settings: ScanSettings) -> (subfolders: [SubfolderInfo], totalFiles: Int, totalBytes: Int64, readErrors: Int, ignored: Int, error: String?) {
        let fm = FileManager.default
        let options = scanOptions(settings)
        let contents: [URL]
        do {
            contents = try fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: scanResourceKeys,
                options: options
            )
        } catch {
            return ([], 0, 0, 0, 0, describeAccessError(error))
        }

        var infos: [SubfolderInfo] = []
        var grandTotalFiles = 0
        var grandTotalBytes: Int64 = 0
        var readErrors = 0
        var ignored = 0
        var looseFiles = 0
        var looseBytes: Int64 = 0
        var looseTypeCounts: [String: (count: Int, bytes: Int64)] = [:]
        var looseList: [LooseFile] = []
        var looseFingerprint: UInt64 = 0

        for item in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let values = try? item.resourceValues(forKeys: scanResourceKeySet)
            // Symbolic links are neither followed nor counted — see `walk`.
            if values?.isSymbolicLink == true { continue }
            if settings.ignores(item.lastPathComponent) { ignored += 1; continue }
            if values?.isDirectory == true {
                let t = walk(item, fm: fm, settings: settings)
                infos.append(SubfolderInfo(
                    name: item.lastPathComponent,
                    url: item,
                    fileCount: t.files,
                    byteSize: t.bytes,
                    subfolderCount: t.immediateSubdirs,
                    fingerprint: t.fingerprint,
                    hadReadError: t.readError
                ))
                grandTotalFiles += t.files
                grandTotalBytes += t.bytes
                ignored += t.ignored
                if t.readError { readErrors += 1 }
            } else if values?.isRegularFile == true {
                looseFiles += 1
                let size = Int64(values?.fileSize ?? 0)
                looseBytes += size
                looseList.append(LooseFile(name: item.lastPathComponent, size: size))
                looseFingerprint &+= entryHash(item.lastPathComponent, isDirectory: false, UInt64(bitPattern: size))
                let ext = item.pathExtension.isEmpty ? "No extension" : item.pathExtension.uppercased()
                looseTypeCounts[ext, default: (0, 0)].count += 1
                looseTypeCounts[ext, default: (0, 0)].bytes += size
            }
        }

        if looseFiles > 0 {
            let typeCounts = looseTypeCounts
                .map { FileTypeCount(ext: $0.key, count: $0.value.count, bytes: $0.value.bytes) }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.ext < $1.ext }
            infos.insert(SubfolderInfo(
                name: looseFilesRowName,
                url: url,
                fileCount: looseFiles,
                byteSize: looseBytes,
                subfolderCount: 0,
                fingerprint: looseFingerprint,
                isLooseFilesRow: true,
                typeCounts: typeCounts,
                looseFiles: looseList
            ), at: 0)
            grandTotalFiles += looseFiles
            grandTotalBytes += looseBytes
        }

        return (infos, grandTotalFiles, grandTotalBytes, readErrors, ignored, nil)
    }

    /// Turns a directory-read failure into a message aimed at the likely cause: a
    /// sandboxed app losing access to a dropped folder. Browse re-grants that access.
    private nonisolated static func describeAccessError(_ error: Error) -> String {
        let nsError = error as NSError
        let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        if underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOTDIR) {
            return "This is a file, not a folder. Click the path above and choose a folder with Browse…"
        }
        if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
            || (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOENT)) {
            return "This folder is no longer available. If it's on an external drive, check that the drive is connected, then Refresh."
        }
        let isPermission = nsError.domain == NSCocoaErrorDomain
            && [NSFileReadNoPermissionError, NSFileReadUnknownError].contains(nsError.code)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EPERM))
        if isPermission {
            return "macOS denied access to this folder. Click the path above and re-select it with Browse… to grant access."
        }
        return "Couldn't read this folder: \(nsError.localizedDescription)"
    }

    /// Recursively totals a directory subtree. The single traversal policy used
    /// everywhere in the app, applied identically at every depth:
    ///
    ///  • hidden entries are skipped unless the user opts in (`settings`);
    ///  • entries matching the user's ignore names are skipped (and tallied in
    ///    `ignored`, an ignored folder counting once) — off unless configured;
    ///  • symbolic links are neither followed nor counted — this rules out link
    ///    cycles, keeps out data that lives outside the tree, and makes the total
    ///    independent of which folder the scan started from;
    ///  • a directory that can't be listed contributes whatever was readable and
    ///    sets `readError`, so a scan interrupted by an I/O error on an external
    ///    drive is reported instead of silently passing as a match.
    private nonisolated static func walk(_ url: URL, fm: FileManager, settings: ScanSettings) -> (files: Int, bytes: Int64, immediateSubdirs: Int, fingerprint: UInt64, ignored: Int, readError: Bool) {
        let options = scanOptions(settings)
        let contents: [URL]
        do {
            contents = try fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: scanResourceKeys,
                options: options
            )
        } catch {
            return (0, 0, 0, 0, 0, true)
        }

        var files = 0
        var bytes: Int64 = 0
        var immediateSubdirs = 0
        var fingerprint: UInt64 = 0
        var ignored = 0
        var readError = false

        for item in contents {
            let values = try? item.resourceValues(forKeys: scanResourceKeySet)
            if values?.isSymbolicLink == true { continue }
            if settings.ignores(item.lastPathComponent) { ignored += 1; continue }
            if values?.isDirectory == true {
                immediateSubdirs += 1
                let sub = walk(item, fm: fm, settings: settings)
                ignored += sub.ignored
                files += sub.files
                bytes += sub.bytes
                fingerprint &+= entryHash(item.lastPathComponent, isDirectory: true, sub.fingerprint)
                readError = readError || sub.readError
            } else if values?.isRegularFile == true {
                let size = Int64(values?.fileSize ?? 0)
                files += 1
                bytes += size
                fingerprint &+= entryHash(item.lastPathComponent, isDirectory: false, UInt64(bitPattern: size))
            }
        }
        return (files, bytes, immediateSubdirs, fingerprint, ignored, readError)
    }
}

// MARK: - Comparison

enum MatchStatus { case match, mismatch, missing }

/// Identifies one folder's scanned children in the shared expansion cache: which
/// column, and the folder's path relative to that column's root (e.g.
/// "capture/look_7185", canonicalized per component). The relative path lets the
/// same nested folder be matched across columns the way top-level rows are
/// matched by name.
struct ChildCacheKey: Hashable {
    let column: UUID
    let relPath: String
}

/// Folder names that look identical can differ invisibly (trailing spaces, case,
/// width/diacritic variants) across volumes and copy tools; treat those as the same folder.
func canonicalFolderName(_ s: String) -> String {
    s.trimmingCharacters(in: .whitespacesAndNewlines)
        .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
}

/// Compares the same folder as seen from each column — one optional `SubfolderInfo`
/// per column, `nil` where the folder is absent. Shared by the top-level rows and
/// by nested rows once their children have been scanned.
func compareEntries(_ entries: [SubfolderInfo?], columnCount: Int) -> MatchStatus {
    let found = entries.compactMap { $0 }
    guard found.count == columnCount else { return .missing }
    // A partially-readable subtree makes an apparent match meaningless.
    if found.contains(where: { $0.hadReadError }) { return .mismatch }
    let first = found[0]
    return found.dropFirst().allSatisfy({
        $0.fileCount == first.fileCount && $0.byteSize == first.byteSize && $0.fingerprint == first.fingerprint
    }) ? .match : .mismatch
}

/// Explains a non-matching row with exact numbers, since the displayed sizes are
/// rounded and can look identical while the byte counts differ. Returns nil for matches.
/// `entries` pairs each column's path (for the message) with its folder, if present.
func compareDetail(_ entries: [(path: String, info: SubfolderInfo?)], columnCount: Int) -> String? {
    let missingFrom = entries.filter { $0.info == nil }.map { $0.path }
    if !missingFrom.isEmpty {
        return "Not found in:\n" + missingFrom.joined(separator: "\n")
    }
    let found = entries.compactMap { $0.info }
    guard let first = found.first else { return nil }
    let totalsDiffer = found.dropFirst().contains { $0.fileCount != first.fileCount || $0.byteSize != first.byteSize }
    let layoutDiffers = found.dropFirst().contains { $0.fingerprint != first.fingerprint }
    let unreadable = found.contains { $0.hadReadError }
    guard totalsDiffer || layoutDiffers || unreadable else { return nil }
    var text = entries.map { e -> String in
        guard let i = e.info else { return "\(e.path): —" }
        return "\(e.path): \(i.fileCount.formatted()) file\(i.fileCount == 1 ? "" : "s"), \(i.byteSize.formatted()) byte\(i.byteSize == 1 ? "" : "s")"
            + (i.hadReadError ? "  ⚠︎ some items unreadable" : "")
    }.joined(separator: "\n")
    if found.allSatisfy(\.isLooseFilesRow), let names = looseFileDifferences(entries) {
        text += "\n\n" + names
    } else if layoutDiffers && !totalsDiffer {
        text += "\n\nSame number of files and total size, but file names or folder layout differ."
            + (found.contains { $0.subfolderCount > 0 } ? " Expand the folder to find where."
               : " Export a report to see which files.")
    }
    if unreadable {
        text += "\n\nCounts are a lower bound — some items couldn't be read, so a match can't be confirmed."
    }
    return text
}

/// Names the loose files that are missing from a column or differ in size.
private func looseFileDifferences(_ entries: [(path: String, info: SubfolderInfo?)]) -> String? {
    let maps = entries.map { e in
        Dictionary((e.info?.looseFiles ?? []).map { (canonicalFolderName($0.name), $0) },
                   uniquingKeysWith: { a, _ in a })
    }
    var displayName: [String: String] = [:]
    for map in maps { for (key, file) in map where displayName[key] == nil { displayName[key] = file.name } }
    let allKeys = displayName.keys.sorted()

    func list(_ keys: [String]) -> String {
        let limit = 8
        let names = keys.prefix(limit).compactMap { displayName[$0] }.joined(separator: ", ")
        return keys.count > limit ? names + " and \(keys.count - limit) more" : names
    }

    var sections: [String] = []
    for (i, e) in entries.enumerated() {
        let missing = allKeys.filter { maps[i][$0] == nil }
        if !missing.isEmpty { sections.append("Missing from \(e.path):\n  " + list(missing)) }
    }
    let sizeDiffers = allKeys.filter { key in
        let sizes = maps.compactMap { $0[key]?.size }
        return sizes.count == maps.count && Set(sizes).count > 1
    }
    if !sizeDiffers.isEmpty { sections.append("Different size:\n  " + list(sizeDiffers)) }
    return sections.isEmpty ? nil : sections.joined(separator: "\n")
}

@MainActor func statusFor(name: String, in columns: [FolderColumn]) -> MatchStatus {
    let key = canonicalFolderName(name)
    let entries = columns.map { $0.subfolders.first(where: { canonicalFolderName($0.name) == key }) }
    return compareEntries(entries, columnCount: columns.count)
}

@MainActor func statusDetail(name: String, in columns: [FolderColumn]) -> String? {
    let key = canonicalFolderName(name)
    let entries = columns.map { col in
        (path: col.path, info: col.subfolders.first(where: { canonicalFolderName($0.name) == key }))
    }
    return compareDetail(entries, columnCount: columns.count)
}

@MainActor func allSubfolderNames(in columns: [FolderColumn]) -> [String] {
    var seenKeys = Set<String>()
    var names: [String] = []
    for name in columns.flatMap({ $0.subfolders.map(\.name) }) {
        if seenKeys.insert(canonicalFolderName(name)).inserted { names.append(name) }
    }
    return names.sorted()
}

// MARK: - Verdict

/// The overall verdict, shared by the status banner and the exported report so
/// the two can never disagree.
enum ComparisonState: Equatable {
    /// Comparing now would be meaningless or would falsely flag everything.
    case notReady(String)
    /// Two or more columns point at the same folder, so they can't verify each other.
    case sameFolder([[Int]])
    /// Drives are disconnected and fewer than two folders are left to compare.
    case tooFewConnected(offline: [Int])
    /// `offline` lists the columns that were not checked; the verdict covers
    /// only the others.
    case identical(offline: [Int])
    case differences(Int, offline: [Int])
}

/// The columns that take part in a comparison. One whose drive is disconnected
/// sits out: it can neither confirm nor contradict anything.
@MainActor func connectedColumns(_ columns: [FolderColumn]) -> [FolderColumn] {
    columns.filter { !$0.isOffline }
}

/// Whether per-row match/missing flags may be shown yet. Comparing against a
/// column that has no folder or is still scanning would flag every row as
/// missing. The single gate for top-level and nested rows alike.
@MainActor func rowsAreComparable(_ columns: [FolderColumn]) -> Bool {
    columns.count > 1 && columns.allSatisfy { $0.url != nil && !$0.isLoading }
}

@MainActor func comparisonState(for columns: [FolderColumn]) -> ComparisonState {
    guard columns.count > 1 else { return .notReady("Add at least two folders to compare.") }
    // Checked before scanning finishes: no scan result can make this valid.
    let duplicates = duplicateFolderGroups(columns.map(\.identity))
    if !duplicates.isEmpty { return .sameFolder(duplicates) }
    if let i = columns.firstIndex(where: { $0.phase == .empty }) {
        return .notReady("No folder has been chosen for column \(i + 1).")
    }
    let connected = connectedColumns(columns)
    if connected.contains(where: { $0.phase == .scanning }) { return .notReady("Folders are still being scanned.") }
    if let i = columns.firstIndex(where: { if case .failed = $0.phase { return true } else { return false } }) {
        return .notReady("Column \(i + 1) couldn't be read.")
    }
    let offline = columns.indices.filter { columns[$0].isOffline }
    if connected.count < 2 { return .tooFewConnected(offline: offline) }
    let mismatchCount = allSubfolderNames(in: connected)
        .filter { statusFor(name: $0, in: connected) != .match }
        .count
    return mismatchCount == 0 ? .identical(offline: offline) : .differences(mismatchCount, offline: offline)
}

/// One difference located as deep as it goes, for the report.
struct FolderDifference {
    let relPath: String
    let detail: String
}

/// Walks down every mismatched branch until it reaches the folders that
/// actually differ. Only mismatched branches are re-scanned, and a mismatch is
/// reported at its own level when none of its children explain it.
func findDifferences(roots: [URL], children: [[SubfolderInfo]], relPath: String,
                                 settings: ScanSettings, into out: inout [FolderDifference]) {
    var seen = Set<String>()
    var names: [String] = []
    for list in children {
        for sub in list where seen.insert(canonicalFolderName(sub.name)).inserted { names.append(sub.name) }
    }
    for name in names.sorted() {
        let key = canonicalFolderName(name)
        let entries = children.map { $0.first(where: { canonicalFolderName($0.name) == key }) }
        guard compareEntries(entries, columnCount: roots.count) != .match else { continue }

        let isLoose = entries.contains { $0?.isLooseFilesRow == true }
        let childPath = relPath.isEmpty ? name : relPath + "/" + name
        let found = entries.compactMap { $0 }
        // Descend even into folders without subfolders: their loose-files row
        // names the exact files that differ.
        if !isLoose, found.count == roots.count {
            let before = out.count
            let grandchildren = found.map { FolderColumn.loadChildren(at: $0.url, settings: settings) }
            findDifferences(roots: roots, children: grandchildren, relPath: childPath,
                            settings: settings, into: &out)
            if out.count > before { continue }
        }

        let folderPath = isLoose ? relPath : childPath
        let detail = compareDetail(
            zip(roots, entries).map { (path: folderPath.isEmpty ? $0.path : $0.path + "/" + folderPath, info: $1) },
            columnCount: roots.count
        )
        let label = isLoose ? (relPath.isEmpty ? "Top level" : relPath) + " — files not in a subfolder" : childPath
        out.append(FolderDifference(relPath: label, detail: detail ?? ""))
    }
}

// MARK: - Export

private func rpad(_ s: String, _ w: Int) -> String {
    if s.count == w { return s }
    if s.count > w { return String(s.prefix(max(0, w - 1))) + "…" }
    return s + String(repeating: " ", count: w - s.count)
}
private func lpad(_ s: String, _ w: Int) -> String {
    s.count >= w ? s : String(repeating: " ", count: w - s.count) + s
}

/// Everything the report needs, captured on the main actor so the (possibly
/// slow) drill-down into differences can run in the background.
struct ReportInput {
    struct Column {
        let name: String
        let url: URL?
        let subfolders: [SubfolderInfo]
        let totalFiles: Int
        let totalBytes: Int64
        let readErrorCount: Int
        let loadError: String?
        let identity: FolderIdentity?
        let ignoredCount: Int
        let offline: Bool
    }
    let columns: [Column]
    let state: ComparisonState
    let settings: ScanSettings
    let appVersion: String

    @MainActor init(columns: [FolderColumn], settings: ScanSettings, appVersion: String) {
        self.columns = columns.map {
            Column(name: $0.name, url: $0.url, subfolders: $0.subfolders, totalFiles: $0.totalFiles,
                   totalBytes: $0.totalBytes, readErrorCount: $0.readErrorCount,
                   loadError: $0.loadError, identity: $0.identity, ignoredCount: $0.ignoredCount,
                   offline: $0.isOffline)
        }
        self.state = comparisonState(for: columns)
        self.settings = settings
        self.appVersion = appVersion
    }
}

func buildReport(_ input: ReportInput) -> String {
    let columns = input.columns
    var lines: [String] = []
    lines.append("Final Count — Folder Comparison Report")
    lines.append("Generated: \(Date().formatted(date: .abbreviated, time: .standard))  ·  Final Count \(input.appVersion)")
    lines.append("Compared: file names, folder layout, file counts, and sizes. File contents are not checksummed.")
    lines.append("Hidden files: \(input.settings.includeHidden ? "included" : "excluded")")
    if input.settings.hasIgnoreRules {
        lines.append("Ignored names: " + input.settings.ignoreNames.joined(separator: ", ")
                     + "  (matching files and folders were left out of every column)")
    }
    lines.append(String(repeating: "─", count: 80))

    for (i, col) in columns.enumerated() {
        lines.append("")
        lines.append("▸ Column \(i + 1): \(col.url == nil ? "(no folder)" : col.name)")
        guard let url = col.url else { continue }
        lines.append("  \(url.path)" + (col.identity?.volumeName.map { "  [\($0)]" } ?? ""))
        if col.offline {
            lines.append("  – NOT CHECKED: this drive isn't connected.")
            continue
        }
        if let error = col.loadError {
            lines.append("  ✗ \(error)")
            continue
        }
        lines.append("    " + String(repeating: "─", count: 68))
        lines.append("  " + rpad("Subfolder", 32) + " " + lpad("Subdirs", 8) + "  " + lpad("Files", 8) + "  " + lpad("Size", 12))
        lines.append("    " + String(repeating: "─", count: 68))
        for sub in col.subfolders {
            let flag = sub.hadReadError ? " ⚠︎" : ""
            lines.append("  " + rpad(sub.name + flag, 32) + " " + lpad(sub.formattedSubfolderCount, 8) + "  " + lpad(sub.formattedCount, 8) + "  " + lpad(sub.formattedSize, 12))
        }
        lines.append("    " + String(repeating: "─", count: 68))
        let totalLabel = "TOTAL (\(col.subfolders.filter { !$0.isLooseFilesRow }.count) folders)"
        let totalSize = ByteCountFormatter.string(fromByteCount: col.totalBytes, countStyle: .file)
        lines.append("  " + rpad(totalLabel, 32) + " " + lpad("—", 8) + "  " + lpad(col.totalFiles.formatted(), 8) + "  " + lpad(totalSize, 12))
        if input.settings.hasIgnoreRules {
            lines.append("  Ignored: \(col.ignoredCount.formatted()) matching item\(col.ignoredCount == 1 ? "" : "s") left out")
        }
    }

    lines.append("")
    lines.append(String(repeating: "─", count: 80))

    func appendNotChecked(_ offline: [Int]) {
        guard !offline.isEmpty else { return }
        lines.append("  NOT CHECKED: \(columnList(offline)) (drive not connected).")
    }

    switch input.state {
    case .notReady(let reason):
        lines.append("– Not compared: \(reason)")
    case .sameFolder(let groups):
        lines.append("✗ NOT VERIFIED — the same folder was selected more than once:")
        for g in groups {
            lines.append("  • \(columnList(g).uppercasingFirst) are the same folder on disk.")
        }
        lines.append("  A folder can't verify itself. Choose the other copy (e.g. the backup drive) and export again.")
    case .tooFewConnected(let offline):
        lines.append("– Not compared: fewer than two folders are on connected drives.")
        appendNotChecked(offline)
    case .identical(let offline):
        let verdict = offline.isEmpty
            ? "✓ All folders are identical"
            : "◐ PARTLY VERIFIED — the \(columns.count - offline.count) connected folders are identical"
        lines.append(verdict + (input.settings.hasIgnoreRules ? ", apart from the ignored names listed above." : "."))
        appendNotChecked(offline)
    case .differences(_, let offline):
        let connected = columns.filter { !$0.offline }
        var diffs: [FolderDifference] = []
        findDifferences(roots: connected.compactMap(\.url), children: connected.map(\.subfolders),
                        relPath: "", settings: input.settings, into: &diffs)
        lines.append("✗ Differences found (\(diffs.count)):")
        for d in diffs {
            lines.append("")
            lines.append("  • \(d.relPath)")
            for detailLine in d.detail.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append(detailLine.isEmpty ? "" : "      " + detailLine)
            }
        }
        if !offline.isEmpty { lines.append("") }
        appendNotChecked(offline)
    }

    let volumeGroups = sameVolumeGroups(columns.map(\.identity))
    if !volumeGroups.isEmpty {
        lines.append("")
        for g in volumeGroups {
            let volume = g.first.flatMap { columns[$0].identity?.volumeName }.map { " (\($0))" } ?? ""
            lines.append("ⓘ \(columnList(g).uppercasingFirst) are on the same drive\(volume); that copy")
            lines.append("  won't protect against the drive itself failing.")
        }
    }
    if columns.contains(where: { $0.readErrorCount > 0 }) {
        lines.append("")
        lines.append("⚠︎ Some folders (marked ⚠︎ above) could not be fully read; their counts are")
        lines.append("  a lower bound and any match involving them is unconfirmed.")
    }

    return lines.joined(separator: "\n")
}

extension String {
    var uppercasingFirst: String { prefix(1).uppercased() + dropFirst() }
}
