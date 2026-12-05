import Darwin
import Foundation
import Testing
@testable import Sweep

/// APFS clone accounting, the hashing edge cases and the hash cache behind the Duplicates section.
/// The scratch folder lives in the temporary directory on the boot volume, which is APFS.
@Suite("Duplicates and clones")
struct DuplicateCloneTests {
    static let size = 2_000_000

    static func randomData(_ count: Int = size) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    /// An original, a copy-on-write clone of it and an ordinary byte-for-byte copy.
    static func makeClones() throws -> (scratch: Scratch, original: String, clone: String, copy: String) {
        let scratch = Scratch("clones")
        let data = randomData()
        let original = scratch.file("original.bin", data)
        let clone = scratch.root + "/clone.bin"
        try #require(clonefile(original, clone, 0) == 0, "clonefile failed: is the temporary folder on APFS?")
        let copy = scratch.file("copy.bin", data)
        return (scratch, original, clone, copy)
    }

    @Test func privateSizeSeesSharedBlocks() throws {
        let t = try Self.makeClones()
        #expect((FS.privateSize(t.original) ?? .max) < 100_000)
        #expect((FS.privateSize(t.clone) ?? .max) < 100_000)
        #expect((FS.privateSize(t.copy) ?? 0) >= Int64(Self.size))
        // Large Files and Space Lens fall back to the stat size only when nothing is shared.
        #expect(FS.reclaimableSize(path: t.copy, fallback: 123) == 123)
        #expect(FS.reclaimableSize(path: t.clone, fallback: Int64(Self.size)) < 100_000)
    }

    @Test func dropsGroupsMadeOnlyOfClones() throws {
        let t = try Self.makeClones()
        try FileManager.default.removeItem(atPath: t.copy)
        let groups = DuplicateScanner.scan(roots: [t.scratch.root], minimum: 1_000, report: { _ in }, cancel: CancelFlag(), cache: nil)
        #expect(groups.isEmpty)
    }

    @Test func reclaimableCountsSharedBlocksOnce() throws {
        let t = try Self.makeClones()
        let groups = DuplicateScanner.scan(roots: [t.scratch.root], minimum: 1_000, report: { _ in }, cancel: CancelFlag(), cache: nil)
        let group = try #require(groups.first)
        #expect(groups.count == 1 && group.files.count == 3)
        let full = Int64(Self.size)
        let slack: Int64 = 100_000
        #expect(group.reclaimable(removing: [t.clone]) < slack)
        #expect(abs(group.reclaimable(removing: [t.original, t.clone]) - full) < slack)
        #expect(abs(group.reclaimable(removing: [t.original, t.clone, t.copy]) - 2 * full) < slack)
        #expect(group.sharesStorage)
    }

    @Test func filesDifferingAfterTheSampledHeadAreNotGrouped() {
        let scratch = Scratch("tail")
        let data = Self.randomData(100_000)
        var other = data
        other[other.count - 1] ^= 0xFF
        scratch.file("a.bin", data)
        scratch.file("b.bin", other)
        let groups = DuplicateScanner.scan(roots: [scratch.root], minimum: 1_000, report: { _ in }, cancel: CancelFlag(), cache: nil)
        #expect(groups.isEmpty)
    }

    @Test func hashCacheRoundTrip() {
        let scratch = Scratch("hashcache")
        let store = History(path: scratch.root + "/history.sqlite")
        let record = FileHashRecord(path: "/tmp/x.bin", inode: 42, size: 1_000, mtime: 1_700_000_000_000_000_000,
                                    quick: "quick", full: "full")
        store.storeHashes([record])
        let cached = store.cachedHashes(for: ["/tmp/x.bin", "/tmp/missing.bin"])
        #expect(cached.count == 1)
        #expect(cached["/tmp/x.bin"]?.full == "full" && cached["/tmp/x.bin"]?.matches(record) == true)
        let touched = FileHashRecord(path: record.path, inode: record.inode, size: record.size, mtime: record.mtime + 1)
        #expect(cached["/tmp/x.bin"]?.matches(touched) == false)
        store.clear()
        #expect(store.cachedHashes(for: ["/tmp/x.bin"]).isEmpty)
    }
}
