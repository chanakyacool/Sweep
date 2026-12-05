import Foundation
import Testing
@testable import Sweep

@Suite("App Leftovers matching")
struct OrphanMatcherTests {
    let matcher = OrphanMatcher(
        knownIdentifiers: ["com.vendor.Editor", "com.shop.app.mac", "com.agent.updater.daemon", "com.github.someone.tool"],
        teamIDs: ["ABCDE12345"],
        isInstalledElsewhere: { $0 == "com.elsewhere.app" })

    // MARK: Parsing

    @Test("parses identifiers from file names", arguments: [
        ("com.gone.App.plist", LeftoverLocation.preferences, "com.gone.App"),
        ("com.gone.App.savedState", .savedState, "com.gone.App"),
        ("com.gone.App.binarycookies", .cookies, "com.gone.App"),
        ("com.gone.App.plist.lockfile", .preferences, "com.gone.App"),
        ("com.gone.app", .caches, "com.gone.app"),
        ("group.com.gone.shared", .groupContainers, "com.gone.shared"),
        ("XYZ9876543.com.gone.app", .groupContainers, "com.gone.app"),
        ("XYZ9876543.group.com.gone.app", .groupContainers, "com.gone.app"),
    ])
    func parses(_ name: String, _ location: LeftoverLocation, _ expected: String) {
        #expect(OrphanMatcher.parse(name, location: location)?.identifier == expected)
    }

    @Test func recordsTheTeamOfAGroupContainer() {
        #expect(OrphanMatcher.parse("XYZ9876543.com.gone.app", location: .groupContainers)?.team == "XYZ9876543")
        // Outside Group Containers a leading component is never a team ID.
        #expect(OrphanMatcher.parse("XYZ9876543.com.gone.app", location: .caches)?.team == nil)
    }

    @Test("ignores names that are not reverse-DNS", arguments: [
        "Google", "Slack", "com.vendor", "CloudKit", "1.2.3", "com.vendor app.x", "com..vendor.app", ".com.vendor.app",
        "verylongtld.vendor.app", "UBF8T346G9.Office",
    ])
    func ignoresPlainNames(_ name: String) {
        #expect(OrphanMatcher.parse(name, location: .groupContainers) == nil)
        #expect(OrphanMatcher.parse(name, location: .applicationSupport) == nil)
    }

    @Test("never touches Apple or system identifiers", arguments: [
        ("com.apple.Safari", LeftoverLocation.caches), ("com.apple.finder.plist", .preferences),
        ("group.com.apple.notes", .groupContainers), ("ABCDE12345.group.com.apple.shared", .groupContainers),
        ("systemgroup.com.apple.configurationprofiles", .groupContainers), ("com.APPLE.Music", .caches),
        ("org.swift.swiftpm", .caches), ("243LU875E5.groups.com.apple.podcasts", .groupContainers),
        ("group.is.workflow.my.app", .applicationScripts), ("org.cups.PrintingPrefs.plist", .preferences),
        ("org.sparkle-project.Sparkle.Autoupdate.plist", .preferences), ("com.electron.dockerdesktop.plist", .preferences),
        ("com.onevcat.Kingfisher.ImageCache.default", .caches), ("com.vercel.cli", .applicationSupport),
    ])
    func protectsApple(_ name: String, _ location: LeftoverLocation) {
        #expect(matcher.evaluate(name, location: location) == nil)
    }

    // MARK: Ownership

    @Test("installed apps own their identifier and helpers", arguments: [
        "com.vendor.editor", "com.vendor.Editor.ShipIt", "com.vendor.editor.helper.renderer",
        // A parent namespace of an installed app is left alone.
        "com.shop.app",
        // Launch agent labels count as installed.
        "com.agent.updater", "com.agent.updater.daemon.plist",
        // Launch Services knows an app installed somewhere unusual.
        "com.elsewhere.app", "com.elsewhere.app.helper",
    ])
    func owned(_ name: String) {
        #expect(matcher.evaluate(name, location: .caches) == nil)
    }

    @Test func flagsAnIdentifierNothingUses() throws {
        let verdict = try #require(matcher.evaluate("com.gone.App", location: .caches))
        #expect(verdict.identifier == "com.gone.App" && verdict.key == "com.gone.app")
        #expect(verdict.reason == .noApp && verdict.selected)
    }

    @Test("selects only regenerable data by default", arguments: LeftoverLocation.allCases)
    func defaultSelection(_ location: LeftoverLocation) {
        let selected = matcher.evaluate("com.gone.app", location: location)?.selected
        if location == .groupContainers {
            #expect(selected == false)
        } else {
            #expect(selected == [.caches, .savedState, .logs].contains(location))
        }
    }

    @Test func sameVendorIsListedButNeverSelected() throws {
        let verdict = try #require(matcher.evaluate("com.vendor.OldTool", location: .caches))
        #expect(verdict.reason == .sameVendor && !verdict.selected)
    }

    @Test func hostingNamespacesAreNotAVendor() throws {
        let verdict = try #require(matcher.evaluate("com.github.other.tool", location: .caches))
        #expect(verdict.reason == .noApp)
    }

    @Test func groupContainersFollowTeamAndVendor() throws {
        // Same team as an installed app: shared data, skipped.
        #expect(matcher.evaluate("ABCDE12345.com.unrelated.name", location: .groupContainers) == nil)
        // Same vendor as an installed app: skipped.
        #expect(matcher.evaluate("group.com.vendor.shared", location: .groupContainers) == nil)
        // Nobody related installed: listed, unselected.
        let verdict = try #require(matcher.evaluate("XYZ9876543.com.gone.shared", location: .groupContainers))
        #expect(verdict.reason == .groupContainer && !verdict.selected)
    }

    @Test func groupIdentifiersOutsideGroupContainersAreTreatedAsGroups() throws {
        let verdict = try #require(matcher.evaluate("group.net.gone.shared", location: .applicationScripts))
        #expect(verdict.identifier == "net.gone.shared" && verdict.reason == .groupContainer && !verdict.selected)
        #expect(matcher.evaluate("group.com.vendor.family", location: .applicationScripts) == nil)
    }

    @Test func containerMetadataWinsOverTheFolderName() {
        // A folder whose metadata names an installed app is not an orphan, whatever it is called.
        #expect(matcher.evaluate("com.gone.app", location: .containers, metadataIdentifier: "com.vendor.Editor") == nil)
        // And the reverse: an innocuous folder name holding an orphaned app's data.
        #expect(matcher.evaluate("3F2A-UUID", location: .containers, metadataIdentifier: "com.gone.app")?.identifier == "com.gone.app")
        // Apple metadata is protected even if the folder name looks foreign.
        #expect(matcher.evaluate("com.gone.app", location: .containers, metadataIdentifier: "com.apple.Notes") == nil)
    }

    // MARK: Scanning a fake Library

    @Test func scansAFakeLibrary() throws {
        let scratch = Scratch("library")
        func folder(_ location: LeftoverLocation) -> String { scratch.root + "/" + location.rawValue }
        scratch.directory("Caches/com.gone.app")
        scratch.directory("Caches/com.vendor.editor")
        scratch.directory("Caches/com.apple.Safari")
        scratch.file("Preferences/com.gone.app.plist")
        scratch.file("Preferences/com.vendor.Editor.plist")
        scratch.directory("Saved Application State/com.gone.app.savedState")
        scratch.directory("Application Support/Google")
        let container = scratch.directory("Containers/9C1D-random")
        let metadata = try PropertyListSerialization.data(fromPropertyList: ["MCMMetadataIdentifier": "com.gone.sandboxed"],
                                                          format: .xml, options: 0)
        scratch.file("Containers/9C1D-random/.com.apple.containermanagerd.metadata.plist", metadata)

        let found = LeftoverScanner.findOrphans(matcher: matcher, library: folder)
        let byPath = Dictionary(uniqueKeysWithValues: found.map { ($0.path, $0) })
        #expect(Set(found.map(\.verdict.key)) == ["com.gone.app", "com.gone.sandboxed"])
        #expect(byPath[folder(.caches) + "/com.gone.app"]?.verdict.selected == true)
        #expect(byPath[folder(.savedState) + "/com.gone.app.savedState"]?.verdict.selected == true)
        #expect(byPath[folder(.preferences) + "/com.gone.app.plist"]?.verdict.selected == false)
        #expect(byPath[container]?.verdict.identifier == "com.gone.sandboxed")
        #expect(byPath[container]?.verdict.selected == false)
    }

    @Test func readsLaunchdLabelsAsInstalled() {
        // Sanity check of the live helper: every label it reports is a non-empty string.
        #expect(LeftoverScanner.launchdIdentifiers().allSatisfy { !$0.isEmpty })
    }

    /// `SWEEP_LIVE_LEFTOVERS=1 swift test --filter liveScan` prints what this Mac's Library would show. Never asserts.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWEEP_LIVE_LEFTOVERS"] == "1"))
    func liveScan() {
        let found = LeftoverScanner.findOrphans(matcher: LeftoverScanner.liveMatcher())
        print("LIVE \(found.count) orphaned entries")
        for entry in found.sorted(by: { $0.path < $1.path }) {
            let name = (entry.path as NSString).lastPathComponent
            print("LIVE \(entry.location.rawValue) | \(name) | \(entry.verdict.reason) | selected: \(entry.verdict.selected)")
        }
    }
}
