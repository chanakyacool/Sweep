import AppKit
import Foundation
import Testing
@testable import Sweep

/// Ports of the pure and engine checks in `SelfTest.run()`, each against its own throwaway directory.

/// A scratch folder removed when the test finishes.
final class Scratch {
    let root: String
    let manager = FileManager.default

    init(_ label: String) {
        root = NSTemporaryDirectory() + "sweep-tests-\(label)-\(UUID().uuidString)"
        try? manager.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    deinit { try? manager.removeItem(atPath: root) }

    @discardableResult
    func file(_ relative: String, _ data: Data = Data("x".utf8)) -> String {
        let path = root + "/" + relative
        try? manager.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        manager.createFile(atPath: path, contents: data)
        return path
    }

    @discardableResult
    func directory(_ relative: String) -> String {
        let path = root + "/" + relative
        try? manager.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}

@Suite("Deletion guard")
struct DeletionGuardTests {
    static let home = FS.home
    static let protectedPaths: [String] = [
        "/", "/System/Library", "/usr/bin/ls", home, home + "/Documents", home + "/Library",
        home + "/Library/Caches", home + "/.Trash", "/Applications", home + "/Library/Keychains/login.keychain-db",
        "relative/path", home + "/Documents/../Documents",
        home + "/Library/Containers", home + "/Library/Group Containers", home + "/Library/Preferences",
    ]
    static let ordinaryPaths: [String] = [
        home + "/Library/Caches/com.example.app", home + "/.Trash/old.zip", home + "/Projects/demo/node_modules",
        "/Applications/Example.app", home + "/Library/Containers/com.example.app",
    ]

    @Test("refuses protected locations", arguments: protectedPaths)
    func refuses(_ path: String) {
        #expect(!Remover.isSafeToRemove(path))
    }

    @Test("allows ordinary items", arguments: ordinaryPaths)
    func allows(_ path: String) {
        #expect(Remover.isSafeToRemove(path))
    }
}

@Suite("File engines")
struct FileEngineTests {
    /// The tree the selftest builds: three identical copies, a hard link, an altered copy and a big node_modules file.
    static func makeTree() -> Scratch {
        let scratch = Scratch("tree")
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var different = payload
        different[150_000] ^= 0xFF
        scratch.file("one.bin", payload)
        scratch.file("a/two.bin", payload)
        scratch.file("a/b/three.bin", payload)
        scratch.file("a/same-size-different.bin", different)
        scratch.file("proj/node_modules/x/index.js", Data(repeating: 1, count: 2_000_000))
        try? scratch.manager.linkItem(atPath: scratch.root + "/one.bin", toPath: scratch.root + "/hardlink.bin")
        return scratch
    }

    @Test func measuresTreeSize() {
        let tree = Self.makeTree()
        let measured = FS.size(of: tree.root)
        #expect(measured >= 3_100_000 && measured < 3_600_000)
    }

    @Test func findsDuplicates() {
        let tree = Self.makeTree()
        let groups = DuplicateScanner.scan(roots: [tree.root], minimum: 100_000, report: { _ in }, cancel: CancelFlag(), cache: nil)
        #expect(groups.count == 1)
        // Three identical copies; the hard link and the altered file are not duplicates.
        #expect(groups.first?.files.count == 3)
    }

    @Test func mapsDisk() throws {
        let tree = Self.makeTree()
        let measured = FS.size(of: tree.root)
        let map = try #require(DiskMapper.map(tree.root, report: { _ in }, cancel: CancelFlag()))
        #expect(map.size == measured)
        #expect(map.children.first?.name == "proj")
    }

    @Test func diskMapStopsWhenCancelled() {
        let tree = Self.makeTree()
        let flag = CancelFlag()
        flag.cancel()
        #expect(DiskMapper.map(tree.root, report: { _ in }, cancel: flag) == nil)
    }

    @Test func removesFilePermanently() {
        let tree = Self.makeTree()
        let path = tree.root + "/a/two.bin"
        let outcome = Remover.remove([Remover.Target(path: path, size: 300_000)], permanently: true)
        #expect(outcome.removed == 1 && outcome.freed == 300_000)
        #expect(!FS.exists(path))
    }

    @Test func refusesProtectedTargets() {
        let outcome = Remover.remove([Remover.Target(path: FS.home + "/Library", size: 1)], permanently: true)
        #expect(outcome.removed == 0 && outcome.failures.count == 1)
        #expect(FS.exists(FS.home + "/Library"))
    }

    @Test func trashRoundTripAndPutBack() throws {
        let scratch = Scratch("trash")
        let name = "sweep-tests-\(UUID().uuidString).tmp"
        let path = scratch.file(name)
        let trashed = Remover.remove([Remover.Target(path: path, size: 1)], permanently: false)
        #expect(trashed.removed == 1 && !FS.exists(path))
        let trashedTo = try #require(trashed.trashed[path])

        let databasePath = scratch.root + "/undo.sqlite"
        let store = History(path: databasePath)
        store.recordCleanup(section: "Undo", targets: [Remover.Target(path: path, size: 1)], outcome: trashed)
        let id = try #require(store.cleanups().first?.id)
        #expect(store.removedItems(cleanup: id).first?.restorable == true)
        let restored = store.putBack(cleanup: id)
        #expect(restored.restored == 1 && restored.failed == 0 && FS.exists(path))
        #expect(store.removedItems(cleanup: id).first?.restorable == false)
        try? FileManager.default.removeItem(atPath: trashedTo)
    }
}

@Suite("History store")
struct HistoryTests {
    @Test func recordsAndClears() throws {
        let scratch = Scratch("history")
        let store = History(path: scratch.root + "/history.sqlite")
        let kept = scratch.file("kept.tmp")
        store.recordCleanup(section: "Test",
                            targets: [Remover.Target(path: "/nonexistent/sweep-a", size: 700), Remover.Target(path: kept, size: 5)],
                            outcome: Remover.Outcome(freed: 700, removed: 1, failures: ["kept"]))
        store.recordScan(section: "Test", bytes: 1_234, items: 3)
        store.sampleDisk(used: 100, total: 1_000)
        store.sampleDisk(used: 200, total: 1_000)

        let logged = store.cleanups()
        #expect(logged.count == 1 && logged.first?.freed == 700 && logged.first?.failures == 1)
        let id = try #require(logged.first?.id)
        #expect(store.removedItems(cleanup: id).map(\.path) == ["/nonexistent/sweep-a"])
        #expect(store.totals().freed == 700)
        #expect(store.freedPerDay(days: 30).last?.freed == 700)
        #expect(store.diskSamples(days: 1).count == 1)
        #expect(store.latestScans().first?.bytes == 1_234)

        store.recordProcesses([("Browser", 12.5, 900), ("Editor", 1.0, 300)])
        store.recordProcesses([("Browser", 7.5, 1_100)])
        let trend = store.processTrends(hours: 1).first
        #expect(trend?.name == "Browser" && trend?.averageCPU == 10 && trend?.peakMemory == 1_100 && trend?.samples == 2)

        store.clear()
        #expect(store.cleanups().isEmpty && store.diskSamples(days: 1).isEmpty)
    }
}

@Suite("Pure helpers")
struct HelperTests {
    static let dockerSizes: [(String, Int64)] = [("1.5GB", 1_500_000_000), ("0B (virtual 187MB)", 0), ("12.4kB", 12_400)]

    @Test("parses Docker sizes", arguments: dockerSizes)
    func parsesDockerSizes(_ text: String, _ expected: Int64) {
        #expect(ContainerScanner.parseSize(text) == expected)
    }

    @Test func foldsHelperProcessesIntoTheirApp() {
        let grouped = Scheduler.aggregate([
            ProcessRow(pid: 1, name: "a", cpu: 2, memory: 100, user: "u", executable: "/Applications/Web.app/Contents/MacOS/Web"),
            ProcessRow(pid: 2, name: "b", cpu: 3, memory: 50, user: "u",
                       executable: "/Applications/Web.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
            ProcessRow(pid: 3, name: "c", cpu: 1, memory: 10, user: "u", executable: "/usr/sbin/daemon"),
        ])
        #expect(grouped.first?.name == "Web" && grouped.first?.cpu == 5 && grouped.first?.memory == 150)
    }

    @Test func groupsSimilarImages() {
        let scratch = Scratch("pictures")
        SelfTest.writeTestImage(scratch.root + "/original.png", side: 400, seed: 3)
        SelfTest.writeTestImage(scratch.root + "/smaller-copy.png", side: 200, seed: 3)
        SelfTest.writeTestImage(scratch.root + "/different.png", side: 400, seed: 11)
        let similar = SimilarImageScanner.scan(roots: [scratch.root], minimumFileSize: 1_000, report: { _ in }, cancel: CancelFlag())
        let names = similar.first?.files.map { ($0.path as NSString).lastPathComponent } ?? []
        #expect(similar.count == 1)
        #expect(names == ["original.png", "smaller-copy.png"])
    }
}

@Suite("Uninstaller sizing")
struct UninstallerSizingTests {
    actor Collector {
        var sizes: [String: Int64] = [:]
        var deliveries = 0
        func add(_ batch: [String: Int64]) {
            sizes.merge(batch) { $1 }
            deliveries += 1
        }
    }

    @Test func measuresEveryPathInBatches() async {
        let scratch = Scratch("sizing")
        let paths = (0..<25).map { scratch.file("app\($0)/payload", Data(repeating: 7, count: 10_000 * ($0 + 1))) }
            .map { ($0 as NSString).deletingLastPathComponent }
        let collector = Collector()
        await UninstallerModel.measure(paths, width: 4) { await collector.add($0) }
        let sizes = await collector.sizes
        #expect(sizes.count == 25)
        #expect(paths.allSatisfy { sizes[$0] == FS.size(of: $0) })
        // Results are batched rather than delivered one at a time.
        #expect(await collector.deliveries < 25)
    }
}
