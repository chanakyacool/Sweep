import AppKit
import Foundation

/// Fast file-system traversal built on `fts(3)`, which is several times quicker than
/// `FileManager.enumerator` for the large trees a disk cleaner has to measure.
enum FS {
    static let home = NSHomeDirectory()

    /// Bundle-like directories that are treated as a single opaque item.
    static let packageExtensions: Set<String> = [
        "app", "framework", "bundle", "plugin", "kext", "appex", "xpc",
        "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx",
        "xcodeproj", "xcworkspace", "xcarchive", "playground", "lproj", "sparsebundle",
        "pages", "numbers", "key", "rtfd", "band", "aplibrary", "photolibrary",
    ]

    static func isPackage(_ name: String) -> Bool {
        packageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    enum Kind { case directory, file, directoryEnd }
    enum Action { case proceed, skip, stop }

    /// A lightweight view over the current `fts` entry. Valid only inside the walk callback.
    struct Entry {
        fileprivate let pointer: UnsafeMutablePointer<FTSENT>

        var path: String { String(cString: pointer.pointee.fts_path) }

        var name: String {
            if pointer.pointee.fts_level == 0 { return (path as NSString).lastPathComponent }
            let offset = Int(pointer.pointee.fts_pathlen) - Int(pointer.pointee.fts_namelen)
            return String(cString: pointer.pointee.fts_path + offset)
        }

        var level: Int { Int(pointer.pointee.fts_level) }
        private var info: stat { pointer.pointee.fts_statp.pointee }

        /// Space actually allocated on disk, which is what gets freed on deletion.
        var size: Int64 { Int64(info.st_blocks) * 512 }
        var logicalSize: Int64 { Int64(info.st_size) }
        var modified: Date { Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)) }
        /// Modification time in whole nanoseconds since 1970: exact, so it is safe as a cache key.
        var modifiedNanoseconds: Int64 { Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec) }
        var accessed: Date { Date(timeIntervalSince1970: TimeInterval(info.st_atimespec.tv_sec)) }
        var inode: UInt64 { UInt64(info.st_ino) }
        var hardLinks: Int { Int(info.st_nlink) }

        /// Cloud placeholders (iCloud, File Provider) whose content is not on this Mac.
        var isDataless: Bool { info.st_flags & 0x4000_0000 != 0 }
    }

    /// Walks `root` depth-first without following symbolic links or crossing volumes.
    /// Returning `.skip` for a directory prunes its subtree; its `.directoryEnd` is still delivered.
    static func walk(_ root: String, _ body: (Kind, Entry) -> Action) {
        guard let cRoot = strdup(root) else { return }
        defer { free(cRoot) }
        let argv: [UnsafeMutablePointer<CChar>?] = [cRoot, nil]
        guard let stream = fts_open(argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
        defer { fts_close(stream) }

        while let entry = fts_read(stream) {
            let kind: Kind
            switch Int32(entry.pointee.fts_info) {
            case FTS_D: kind = .directory
            case FTS_F: kind = .file
            case FTS_DP, FTS_DNR: kind = .directoryEnd
            default: continue
            }
            switch body(kind, Entry(pointer: entry)) {
            case .proceed: break
            case .skip: if kind == .directory { fts_set(stream, entry, FTS_SKIP) }
            case .stop: return
            }
        }
    }

    /// Allocated size of a file or of an entire directory tree. Hard links are counted once.
    static func size(of path: String, cancel: CancelFlag? = nil) -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return 0 }
        guard info.st_mode & S_IFMT == S_IFDIR else { return Int64(info.st_blocks) * 512 }

        var total: Int64 = 0
        var seenInodes = Set<UInt64>()
        var visited = 0
        walk(path) { kind, entry in
            visited += 1
            if visited % 4_096 == 0, cancel?.isCancelled == true { return .stop }
            guard kind == .file else { return .proceed }
            if entry.hardLinks > 1, !seenInodes.insert(entry.inode).inserted { return .proceed }
            total += entry.size
            return .proceed
        }
        return total
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Full paths of the immediate children of a directory; empty when unreadable.
    static func children(of directory: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0 != ".DS_Store" && $0 != ".localized" }.map { "\(directory)/\($0)" }
    }

    static func modified(_ path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
    }
}

// MARK: - APFS clones

extension FS {
    /// What APFS knows about how a file's data blocks are shared with clones (`cp -c`, Finder "Duplicate").
    struct CloneInfo: Sendable {
        /// Bytes that only this file owns, i.e. what deleting it frees right away.
        let privateSize: Int64?
        /// Identifies the data stream; pure clones of one another share it.
        let cloneID: UInt64?
        /// Number of files (this one included) that share all of this file's blocks, where the volume tracks it.
        let cloneCount: Int?
        let mayShareBlocks: Bool
    }

    // From <sys/attr.h> and <sys/stat.h>; not all are imported into Swift.
    private static let attrCmnReturnedAttrs: attrgroup_t = 0x8000_0000
    private static let attrCmnextPrivateSize: attrgroup_t = 0x0000_0008
    private static let attrCmnextCloneID: attrgroup_t = 0x0000_0100
    private static let attrCmnextExtFlags: attrgroup_t = 0x0000_0200
    private static let attrCmnextCloneRefCount: attrgroup_t = 0x0000_1000
    private static let fsoptNoFollow: UInt32 = 0x0000_0001
    private static let fsoptAttrCmnExtended: UInt32 = 0x0000_0020
    private static let efMayShareBlocks: UInt64 = 0x0000_0001

    /// Clone details from `getattrlist(2)`, or nil where the volume does not report them (anything but APFS).
    /// Costs one system call; symbolic links are not followed.
    static func cloneInfo(_ path: String) -> CloneInfo? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrCmnReturnedAttrs
        // With FSOPT_ATTR_CMN_EXTENDED the fork group carries the extended common (CMNEXT) attributes.
        request.forkattr = attrCmnextPrivateSize | attrCmnextCloneID | attrCmnextExtFlags | attrCmnextCloneRefCount
        // u_int32_t length, attribute_set_t, then each returned attribute in bit order, packed on 4-byte boundaries.
        var buffer = [UInt8](repeating: 0, count: 64)
        let status = buffer.withUnsafeMutableBytes {
            getattrlist(path, &request, $0.baseAddress, $0.count, fsoptAttrCmnExtended | fsoptNoFollow)
        }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> CloneInfo? in
            let returned = raw.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attrgroup_t>.size * 4, as: attrgroup_t.self)
            guard returned & attrCmnextExtFlags != 0 else { return nil }
            var offset = 4 + MemoryLayout<attribute_set_t>.size
            func next<T>(_ bit: attrgroup_t, _ type: T.Type) -> T? {
                guard returned & bit != 0 else { return nil }
                defer { offset += MemoryLayout<T>.size }
                return raw.loadUnaligned(fromByteOffset: offset, as: T.self)
            }
            let privateSize = next(attrCmnextPrivateSize, Int64.self)
            let cloneID = next(attrCmnextCloneID, UInt64.self)
            let flags = next(attrCmnextExtFlags, UInt64.self) ?? 0
            let refCount = next(attrCmnextCloneRefCount, UInt32.self)
            return CloneInfo(privateSize: privateSize, cloneID: cloneID, cloneCount: refCount.map(Int.init),
                             mayShareBlocks: flags & efMayShareBlocks != 0)
        }
    }

    /// Bytes deleting `path` would free immediately: its allocated size minus blocks shared with
    /// APFS clones or trapped in snapshots. Nil when the volume cannot say (non-APFS, or no access).
    static func privateSize(_ path: String) -> Int64? {
        cloneInfo(path)?.privateSize
    }

    /// Space that removing `path` reclaims. `fallback` (normally the `st_blocks` size the caller
    /// already has) is returned unchanged for files that share no blocks or on volumes without clone
    /// support, so the extra cost is one `getattrlist` per call. Hard links are the caller's concern.
    static func reclaimableSize(path: String, fallback: Int64) -> Int64 {
        guard let info = cloneInfo(path), info.mayShareBlocks, let privateSize = info.privateSize else { return fallback }
        return min(privateSize, fallback)
    }
}

// MARK: - Removal

/// The single choke point through which Sweep deletes anything.
enum Remover {
    struct Target: Sendable {
        let path: String
        let size: Int64
    }

    struct Outcome: Sendable {
        var freed: Int64 = 0
        var removed = 0
        var failures: [String] = []
        /// Original path to its new location in the Trash, for items that can be put back.
        var trashed: [String: String] = [:]

        static func + (a: Outcome, b: Outcome) -> Outcome {
            Outcome(freed: a.freed + b.freed, removed: a.removed + b.removed, failures: a.failures + b.failures,
                    trashed: a.trashed.merging(b.trashed) { _, new in new })
        }
    }

    private static let protectedExact: Set<String> = {
        let h = FS.home
        var set: Set<String> = [
            "/", "/Applications", "/Library", "/System", "/Users", "/Volumes", "/bin", "/sbin", "/usr",
            "/etc", "/var", "/tmp", "/private", "/opt", "/cores", "/dev",
            h, "\(h)/.Trash", "\(h)/Library/Application Support", "\(h)/Library/Preferences",
            "\(h)/Library/Containers", "\(h)/Library/Group Containers", "\(h)/Library/Caches",
            "\(h)/Library/Logs", "\(h)/Library/Mobile Documents", "\(h)/Library/Keychains",
        ]
        for folder in ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public", "Applications"] {
            set.insert("\(h)/\(folder)")
        }
        return set
    }()

    private static let protectedPrefixes = ["/System/", "/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/lib/", "/usr/libexec/", "/private/var/db/"]

    /// Rejects anything that is a system location or a top-level user folder.
    static func isSafeToRemove(_ path: String) -> Bool {
        let standard = (path as NSString).standardizingPath
        guard standard.hasPrefix("/"), standard == path, !path.contains("/../") else { return false }
        if protectedExact.contains(standard) { return false }
        if protectedPrefixes.contains(where: standard.hasPrefix) { return false }
        if standard.hasPrefix(FS.home + "/Library/Keychains/") { return false }
        return standard.split(separator: "/").count >= 2
    }

    /// Removes items and records the result in the history under the given section name.
    static func remove(_ targets: [Target], permanently: Bool, viaFinderOnFailure: Bool = false, logAs section: String) -> Outcome {
        let outcome = remove(targets, permanently: permanently, viaFinderOnFailure: viaFinderOnFailure)
        History.shared.recordCleanup(section: section, targets: targets, outcome: outcome)
        return outcome
    }

    /// Moves items to the Trash, or deletes them outright when `permanently` is set.
    static func remove(_ targets: [Target], permanently: Bool, viaFinderOnFailure: Bool = false) -> Outcome {
        var outcome = Outcome()
        let manager = FileManager.default
        for target in targets {
            guard isSafeToRemove(target.path) else {
                outcome.failures.append("\(Fmt.tilde(target.path)): protected location")
                continue
            }
            guard FS.exists(target.path) else { continue }
            let url = URL(fileURLWithPath: target.path)
            do {
                if permanently {
                    try manager.removeItem(at: url)
                } else {
                    var location: NSURL?
                    try manager.trashItem(at: url, resultingItemURL: &location)
                    if let path = location?.path { outcome.trashed[target.path] = path }
                }
                outcome.freed += target.size
                outcome.removed += 1
            } catch {
                if viaFinderOnFailure, !permanently, trashWithFinder(target.path) {
                    outcome.freed += target.size
                    outcome.removed += 1
                } else {
                    outcome.failures.append("\(Fmt.tilde(target.path)): \(error.localizedDescription)")
                }
            }
        }
        return outcome
    }

    /// Finder can authenticate to trash root-owned items such as App Store apps.
    private static func trashWithFinder(_ path: String) -> Bool {
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Finder\" to delete (POSIX file \"\(escaped)\" as alias)"
        return Shell.run("/usr/bin/osascript", ["-e", script], timeout: 120).ok && !FS.exists(path)
    }
}
