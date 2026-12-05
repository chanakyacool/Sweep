import CryptoKit
import Foundation
import SwiftUI

// MARK: - Large & old files

enum FileKind: String, CaseIterable, Identifiable {
    case video = "Video", audio = "Audio", image = "Image", archive = "Archive"
    case diskImage = "Disk Image", document = "Document", other = "Other"

    var id: String { rawValue }

    private static let table: [String: FileKind] = {
        var map: [String: FileKind] = [:]
        func add(_ kind: FileKind, _ extensions: String) {
            for ext in extensions.split(separator: " ") { map[String(ext)] = kind }
        }
        add(.video, "mp4 mov mkv avi m4v wmv flv webm mpg mpeg ts")
        add(.audio, "mp3 wav aiff flac m4a aac ogg caf")
        add(.image, "jpg jpeg png heic tiff tif raw cr2 nef arw psd gif bmp dng")
        add(.archive, "zip tar gz tgz bz2 xz 7z rar zst jar war")
        add(.diskImage, "dmg iso img pkg xip vmdk qcow2 vdi ova")
        add(.document, "pdf doc docx xls xlsx ppt pptx csv json sql txt log epub")
        return map
    }()

    static func of(_ name: String) -> FileKind {
        table[(name as NSString).pathExtension.lowercased()] ?? .other
    }
}

struct FileHit: Identifiable, Sendable {
    var id: String { path }
    let path: String
    let name: String
    let size: Int64
    let modified: Date
    let kindName: String

    var folder: String { Fmt.tilde((path as NSString).deletingLastPathComponent) }
}

enum AgeFilter: String, CaseIterable, Identifiable {
    case any = "Any age", month = "Older than 1 month", halfYear = "Older than 6 months", year = "Older than 1 year"
    var id: String { rawValue }
    var cutoff: Date? {
        switch self {
        case .any: return nil
        case .month: return Date().addingTimeInterval(-30 * 86_400)
        case .halfYear: return Date().addingTimeInterval(-182 * 86_400)
        case .year: return Date().addingTimeInterval(-365 * 86_400)
        }
    }
}

enum LargeFileScanner {
    /// Finds files of at least `minimum` bytes under the home folder, ignoring app data and packages.
    static func scan(minimum: Int64, report: ProgressReport, cancel: CancelFlag) -> [FileHit] {
        var hits: [FileHit] = []
        var visited = 0
        FS.walk(FS.home) { kind, entry in
            visited += 1
            if visited % 2_048 == 0 {
                if cancel.isCancelled { return .stop }
                if kind == .directory { report(Fmt.tilde(entry.path)) }
            }
            switch kind {
            case .directory:
                guard entry.level > 0 else { return .proceed }
                let name = entry.name
                if name.hasPrefix(".") || FS.isPackage(name) { return .skip }
                if entry.level == 1, name == "Library" || name == "Applications" { return .skip }
                return Prefs.isExcluded(entry.path) ? .skip : .proceed
            case .file:
                guard entry.size >= minimum, !entry.isDataless else { return .proceed }
                let name = entry.name
                guard !name.hasPrefix(".") else { return .proceed }
                hits.append(FileHit(path: entry.path, name: name, size: entry.size,
                                    modified: entry.modified, kindName: FileKind.of(name).rawValue))
                return .proceed
            case .directoryEnd:
                return .proceed
            }
        }
        return hits.sorted { $0.size > $1.size }
    }
}

@MainActor
final class LargeFilesModel: ObservableObject {
    @Published private(set) var results: [FileHit] = []
    @Published private(set) var state: ScanState = .idle
    @Published private(set) var progress = ""
    @Published private(set) var lastOutcome: Remover.Outcome?
    @Published var selection = Set<String>()
    @Published var sortOrder = [KeyPathComparator(\FileHit.size, order: .reverse)]
    @Published var ageFilter: AgeFilter = .any
    @Published var kindFilter: String = "All"
    @Published var search = ""

    private var cancelFlag = CancelFlag()

    var filtered: [FileHit] {
        let cutoff = ageFilter.cutoff
        let needle = search.lowercased()
        return results.filter { hit in
            if let cutoff, hit.modified > cutoff { return false }
            if kindFilter != "All", hit.kindName != kindFilter { return false }
            if !needle.isEmpty, !hit.path.lowercased().contains(needle) { return false }
            return true
        }.sorted(using: sortOrder)
    }

    var totalSize: Int64 { results.reduce(0) { $0 + $1.size } }
    var selectedSize: Int64 { results.reduce(0) { $0 + (selection.contains($1.id) ? $1.size : 0) } }

    func scan() { Task { await scanAndWait() } }

    func scanAndWait() async {
        guard state != .scanning, state != .cleaning else { return }
        state = .scanning
        progress = "Preparing…"
        lastOutcome = nil
        selection = []
        let flag = CancelFlag()
        cancelFlag = flag
        let minimum = Prefs.largeMinBytes
        let report: ProgressReport = { [weak self] text in Task { @MainActor in self?.progress = text } }
        let found = await Task.detached(priority: .userInitiated) {
            LargeFileScanner.scan(minimum: minimum, report: report, cancel: flag)
        }.value
        results = flag.isCancelled ? [] : found
        state = flag.isCancelled ? .idle : .ready
    }

    func cancel() { cancelFlag.cancel() }

    func removeSelected() async {
        guard state == .ready, !selection.isEmpty else { return }
        state = .cleaning
        let targets = results.filter { selection.contains($0.id) }.map { Remover.Target(path: $0.path, size: $0.size) }
        let permanently = Prefs.permanentDelete
        let outcome = await Task.detached { Remover.remove(targets, permanently: permanently, logAs: "Large & Old Files") }.value
        results.removeAll { selection.contains($0.id) && !FS.exists($0.path) }
        selection = []
        lastOutcome = outcome
        state = .ready
    }
}

// MARK: - Duplicates

struct DuplicateFile: Identifiable, Sendable {
    var id: String { path }
    let path: String
    let modified: Date
    /// Bytes that deleting this copy on its own frees: the group size for an ordinary copy,
    /// close to zero for an APFS clone whose blocks are shared with another copy.
    let reclaimable: Int64
    /// APFS data-stream identifier; copies that are clones of one another share it.
    let cloneID: UInt64?
    /// How many files on the volume share all of this file's blocks, this one included, when known.
    let cloneCount: Int?
}

struct DuplicateGroup: Identifiable, Sendable {
    let id: String          // content hash
    /// Allocated size of one copy.
    let size: Int64
    var files: [DuplicateFile]

    /// Space freed by keeping the oldest copy and removing the rest.
    var wasted: Int64 { reclaimable(removing: Set(files.dropFirst().map(\.id))) }
    var name: String { (files.first?.path as NSString?)?.lastPathComponent ?? "" }
    /// True when some copies are APFS clones, so removing them frees less than their size suggests.
    var sharesStorage: Bool { files.contains { $0.reclaimable < size } }

    func reclaimable(removing ids: Set<String>) -> Int64 {
        targets(removing: ids).reduce(0) { $0 + $1.size }
    }

    /// Removal targets for the given copies, sized so that they add up to the space really freed.
    /// Each copy is worth its private size; when every member of a clone family goes, and the volume
    /// confirms none lives outside this group, the blocks they shared are freed too.
    func targets(removing ids: Set<String>) -> [Remover.Target] {
        var families: [UInt64: [DuplicateFile]] = [:]
        for file in files { if let clone = file.cloneID { families[clone, default: []].append(file) } }
        var credited = Set<UInt64>()
        return files.filter { ids.contains($0.id) }.map { file in
            var freed = file.reclaimable
            if let clone = file.cloneID, let family = families[clone], family.count > 1, credited.insert(clone).inserted,
               family.allSatisfy({ ids.contains($0.id) }), let count = file.cloneCount, count <= family.count {
                freed += max(0, size - family.reduce(0) { $0 + $1.reclaimable })
            }
            return Remover.Target(path: file.path, size: freed)
        }
    }
}

enum DuplicateScanner {
    /// Three-stage match: identical size, then a cheap head/tail hash, then a full SHA-256.
    /// Only byte-for-byte identical files end up in the same group. Hashing runs across all cores,
    /// and hashes are reused from `cache` for files whose path, inode, size and mtime are unchanged
    /// (pass nil to neither read nor write the cache). Groups whose copies are APFS clones of one
    /// another, and so would free almost nothing, are left out.
    static func scan(roots: [String], minimum: Int64, report: ProgressReport, cancel: CancelFlag,
                     cache: History? = History.shared) -> [DuplicateGroup] {
        struct Candidate { let path: String; let modified: Date; let allocated: Int64; let record: FileHashRecord }
        var bySize: [Int64: [Candidate]] = [:]
        var seenInodes = Set<UInt64>()
        var visited = 0

        for root in roots {
            FS.walk(root) { kind, entry in
                visited += 1
                if visited % 2_048 == 0 {
                    if cancel.isCancelled { return .stop }
                    if kind == .directory { report("Indexing " + Fmt.tilde(entry.path)) }
                }
                switch kind {
                case .directory:
                    guard entry.level > 0 else { return .proceed }
                    let name = entry.name
                    if name.hasPrefix(".") || FS.isPackage(name) || Prefs.isExcluded(entry.path) { return .skip }
                    return .proceed
                case .file:
                    let logical = entry.logicalSize
                    guard logical >= minimum, !entry.isDataless, !entry.name.hasPrefix(".") else { return .proceed }
                    // The same inode reached twice is one file, not a duplicate.
                    guard seenInodes.insert(entry.inode).inserted else { return .proceed }
                    let path = entry.path
                    let record = FileHashRecord(path: path, inode: entry.inode, size: logical, mtime: entry.modifiedNanoseconds)
                    bySize[logical, default: []].append(Candidate(path: path, modified: entry.modified, allocated: entry.size, record: record))
                    return .proceed
                case .directoryEnd:
                    return .proceed
                }
            }
            if cancel.isCancelled { return [] }
        }

        let candidates = bySize.values.filter { $0.count > 1 }.flatMap { $0 }
        guard !candidates.isEmpty else { return [] }
        report("Comparing \(candidates.count) files")
        var records = candidates.map(\.record)
        if let cache {
            let cached = cache.cachedHashes(for: records.map(\.path))
            for index in records.indices {
                if let hit = cached[records[index].path], hit.matches(records[index]) { records[index] = hit }
            }
        }

        // Stage two: head and tail. Files no larger than two samples are hashed whole, so the quick hash is final.
        let needQuick = records.indices.filter { records[$0].quick == nil }
        hashInParallel(needQuick, records: &records, quick: true, report: report, cancel: cancel)
        if cancel.isCancelled { return [] }
        var byQuickHash: [String: [Int]] = [:]
        for index in records.indices {
            if let quick = records[index].quick { byQuickHash["\(records[index].size):\(quick)", default: []].append(index) }
        }
        let quickMatches = byQuickHash.values.filter { $0.count > 1 }.flatMap { $0 }
        for index in quickMatches where records[index].size <= 2 * sampleLength {
            records[index].full = records[index].quick
        }

        // Stage three: the whole file, for those still alike.
        let needFull = quickMatches.filter { records[$0].full == nil }
        hashInParallel(needFull, records: &records, quick: false, report: report, cancel: cancel)
        if cancel.isCancelled { return [] }

        let temporary = NSTemporaryDirectory()
        cache?.storeHashes(records.filter { $0.quick != nil && !$0.path.hasPrefix(temporary) })

        var byFullHash: [String: [Int]] = [:]
        for index in quickMatches {
            if let full = records[index].full { byFullHash[full, default: []].append(index) }
        }
        var groups: [DuplicateGroup] = []
        for (digest, same) in byFullHash where same.count > 1 {
            let size = candidates[same[0]].allocated
            let files = same.map { index -> DuplicateFile in
                let candidate = candidates[index]
                let clone = FS.cloneInfo(candidate.path)
                var reclaimable = candidate.allocated
                if let clone, clone.mayShareBlocks, let privateSize = clone.privateSize { reclaimable = min(privateSize, reclaimable) }
                return DuplicateFile(path: candidate.path, modified: candidate.modified, reclaimable: reclaimable,
                                     cloneID: clone?.cloneID, cloneCount: clone?.cloneCount)
            }.sorted { $0.modified < $1.modified }
            let group = DuplicateGroup(id: digest, size: size, files: files)
            // Copies that are clones of one another free next to nothing when removed.
            if group.wasted * 100 >= size { groups.append(group) }
        }
        return groups.sorted { $0.wasted > $1.wasted }
    }

    /// Hashes `records[i]` for every index given, spread across the cores, storing the result in
    /// `quick` or `full`. Files that cannot be read are left without a hash and so never match.
    private static func hashInParallel(_ indices: [Int], records: inout [FileHashRecord], quick: Bool,
                                       report: ProgressReport, cancel: CancelFlag) {
        guard !indices.isEmpty else { return }
        let paths = indices.map { records[$0].path }
        var digests = [String?](repeating: nil, count: indices.count)
        let lock = NSLock()
        var done = 0
        var lastReport = Date.distantPast
        digests.withUnsafeMutableBufferPointer { buffer in
            let storage = buffer
            DispatchQueue.concurrentPerform(iterations: paths.count) { slot in
                if cancel.isCancelled { return }
                let digest = hash(paths[slot], quick: quick)
                lock.lock()
                storage[slot] = digest
                done += 1
                let now = Date()
                if done == paths.count || now.timeIntervalSince(lastReport) > 0.1 {
                    lastReport = now
                    report("Comparing \(done) of \(paths.count) files")
                }
                lock.unlock()
            }
        }
        for (slot, index) in indices.enumerated() {
            if quick { records[index].quick = digests[slot] } else { records[index].full = digests[slot] }
        }
    }

    private static let sampleLength = 65_536
    private static let chunkLength = 1 << 20

    /// SHA-256 of a file as lowercase hex. The quick form covers the first and last 64 KB,
    /// which is the whole file when it is no larger than 128 KB.
    static func hash(_ path: String, quick: Bool) -> String? {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: quick ? 2 * sampleLength : chunkLength, alignment: 16)
        defer { buffer.deallocate() }
        var hasher = SHA256()

        /// Feeds up to `count` bytes from `offset` (or the current position when nil) into the hasher.
        func feed(_ count: Int, at offset: off_t? = nil) -> Int? {
            var total = 0
            while total < count {
                let target = buffer.baseAddress! + total
                let got = offset.map { pread(descriptor, target, count - total, $0 + off_t(total)) } ?? read(descriptor, target, count - total)
                if got < 0 { if errno == EINTR { continue }; return nil }
                if got == 0 { break }
                total += got
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<total]))
            return total
        }

        if quick {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return nil }
            if info.st_size <= off_t(2 * sampleLength) {
                guard feed(2 * sampleLength, at: 0) != nil else { return nil }
            } else {
                guard feed(sampleLength, at: 0) != nil, feed(sampleLength, at: info.st_size - off_t(sampleLength)) != nil else { return nil }
            }
        } else {
            while true {
                guard let got = feed(chunkLength) else { return nil }
                if got < chunkLength { break }
            }
        }
        return hex(hasher.finalize())
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        var characters: [UInt8] = []
        characters.reserveCapacity(64)
        for byte in bytes {
            characters.append(hexDigits[Int(byte >> 4)])
            characters.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: characters, as: UTF8.self)
    }
}

@MainActor
final class DuplicatesModel: ObservableObject {
    @Published var roots: [String] = ["Downloads", "Documents", "Desktop", "Pictures", "Movies", "Music"]
        .map { FS.home + "/" + $0 }.filter(FS.isDirectory)
    @Published private(set) var groups: [DuplicateGroup] = []
    @Published private(set) var state: ScanState = .idle
    @Published private(set) var progress = ""
    @Published private(set) var lastOutcome: Remover.Outcome?
    @Published var selection = Set<String>()

    private var cancelFlag = CancelFlag()

    var wasted: Int64 { groups.reduce(0) { $0 + $1.wasted } }

    var selectedSize: Int64 {
        groups.reduce(0) { $0 + $1.reclaimable(removing: selection) }
    }

    /// Groups in which every copy is selected, i.e. nothing would be left.
    var fullySelectedGroups: Int {
        groups.filter { group in group.files.allSatisfy { selection.contains($0.id) } }.count
    }

    func scan() {
        guard state != .scanning, state != .cleaning, !roots.isEmpty else { return }
        state = .scanning
        progress = "Preparing…"
        lastOutcome = nil
        selection = []
        let flag = CancelFlag()
        cancelFlag = flag
        let roots = self.roots
        let minimum = Prefs.duplicateMinBytes
        let report: ProgressReport = { [weak self] text in Task { @MainActor in self?.progress = text } }
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                DuplicateScanner.scan(roots: roots, minimum: minimum, report: report, cancel: flag)
            }.value
            groups = flag.isCancelled ? [] : found
            state = flag.isCancelled ? .idle : .ready
        }
    }

    func cancel() { cancelFlag.cancel() }

    /// Returns to the folder-selection screen.
    func reset() {
        guard state == .ready else { return }
        groups = []
        selection = []
        lastOutcome = nil
        state = .idle
    }

    /// Selects every copy except the oldest in each group.
    func autoSelect() {
        selection = Set(groups.flatMap { $0.files.dropFirst().map(\.id) })
    }

    func removeSelected() async {
        guard state == .ready, !selection.isEmpty else { return }
        state = .cleaning
        let targets = groups.flatMap { $0.targets(removing: selection) }
        let permanently = Prefs.permanentDelete
        let outcome = await Task.detached { Remover.remove(targets, permanently: permanently, logAs: "Duplicates") }.value
        for index in groups.indices {
            groups[index].files.removeAll { selection.contains($0.id) && !FS.exists($0.path) }
        }
        groups.removeAll { $0.files.count < 2 }
        selection = []
        lastOutcome = outcome
        state = .ready
    }
}
