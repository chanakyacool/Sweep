import AppKit
import Foundation
import Security

// MARK: - App Leftovers (support files of apps that are no longer installed)

/// The folders in ~/Library where apps keep data named after their bundle identifier.
enum LeftoverLocation: String, CaseIterable, Sendable {
    case applicationSupport = "Application Support"
    case caches = "Caches"
    case containers = "Containers"
    case groupContainers = "Group Containers"
    case preferences = "Preferences"
    case savedState = "Saved Application State"
    case httpStorages = "HTTPStorages"
    case webKit = "WebKit"
    case logs = "Logs"
    case applicationScripts = "Application Scripts"
    case cookies = "Cookies"

    var path: String { FS.home + "/Library/" + rawValue }

    /// Only data an app regenerates on its own is ever selected for the user.
    var selectedByDefault: Bool { self == .caches || self == .savedState || self == .logs }
}

/// Decides whether a ~/Library entry belongs to an app that is no longer installed.
/// Pure apart from the optional Launch Services lookup, so it can be tested with made-up identifiers.
struct OrphanMatcher: Sendable {
    enum Reason: Equatable, Sendable {
        /// Nothing installed uses the identifier or anything related to it.
        case noApp
        /// Other apps from the same developer are installed; the data may be shared.
        case sameVendor
        /// A shared group container; its owner cannot be confirmed.
        case groupContainer
    }

    struct Verdict: Equatable, Sendable {
        /// The identifier as written on disk, e.g. `com.Vendor.App`.
        let identifier: String
        let selected: Bool
        let reason: Reason
        var key: String { identifier.lowercased() }
    }

    /// Identifiers that are never reported: Apple's own (Shortcuts still uses Workflow's `is.workflow`, printing uses CUPS),
    /// namespaces of command-line toolchains, and third-party frameworks and runtimes that many apps embed under the
    /// framework's name rather than the app's, so their data cannot be tied to one app.
    static let protectedPrefixes = [
        "com.apple.", "group.com.apple.", "groups.com.apple.", "systemgroup.", "is.workflow.", "org.cups.",
        "org.swift.", "org.llvm.", "org.python.",
        "org.sparkle-project.", "com.segment.", "com.bugsnag.", "com.onevcat.", "com.crashlytics", "io.sentry.",
        "com.getsentry.", "com.google.firebase", "com.firebase.", "com.mixpanel.", "com.amplitude.", "net.hockeyapp.",
        "com.microsoft.appcenter", "io.realm.", "com.squareup.", "com.facebook.sdk", "com.electron.", "com.github.electron",
    ]
    /// Hosting namespaces that say nothing about who the developer is.
    private static let genericVendors: Set<String> = ["com.github", "io.github", "com.gitlab", "io.gitlab", "org.sourceforge", "net.sourceforge"]
    private static let strippedSuffixes = [".lockfile", ".plist", ".savedstate", ".binarycookies", ".sfl2", ".sfl3", ".sfl4", ".log"]

    private let known: Set<String>
    private let knownList: [String]
    private let vendors: Set<String>
    private let teams: Set<String>
    private let isInstalledElsewhere: @Sendable (String) -> Bool

    /// - Parameters:
    ///   - knownIdentifiers: bundle identifiers of installed apps, their helpers, running apps, launchd labels and the like.
    ///   - teamIDs: code-signing team identifiers of installed apps.
    ///   - isInstalledElsewhere: asks Launch Services whether an app with this identifier exists anywhere.
    init(knownIdentifiers: some Sequence<String>, teamIDs: some Sequence<String> = [String](),
         isInstalledElsewhere: @escaping @Sendable (String) -> Bool = { _ in false }) {
        let lowered = Set(knownIdentifiers.map { $0.lowercased() }.filter { !$0.isEmpty })
        known = lowered
        knownList = Array(lowered)
        vendors = Set(lowered.compactMap(Self.vendor(of:)))
        teams = Set(teamIDs.map { $0.uppercased() })
        self.isInstalledElsewhere = isInstalledElsewhere
    }

    // MARK: Parsing

    struct Parsed: Equatable {
        let identifier: String
        var team: String?
        /// An app group (`group.…` or team-prefixed) rather than a single app's identifier.
        var isGroup = false
    }

    /// Extracts a reverse-DNS identifier from a folder or file name, or nil when the name is not one.
    /// Group names may carry a team ID (`ABCDE12345.com.vendor.app`) or a `group.`/`groups.` prefix; both are removed.
    static func parse(_ entryName: String, location: LeftoverLocation) -> Parsed? {
        var name = entryName
        var stripped = true
        while stripped {
            stripped = false
            for suffix in strippedSuffixes where name.lowercased().hasSuffix(suffix) {
                name.removeLast(suffix.count)
                stripped = true
            }
        }
        if isProtected(name) { return nil }
        var team: String?
        var isGroup = location == .groupContainers
        if location == .groupContainers || location == .applicationScripts {
            let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
            if parts.count == 2, isTeamID(parts[0]) {
                team = parts[0]
                name = parts[1]
                isGroup = true
            }
        }
        for prefix in ["group.", "groups."] where name.lowercased().hasPrefix(prefix) {
            name.removeFirst(prefix.count)
            isGroup = true
        }
        if isProtected(name) || name.lowercased().contains("com.apple.") { return nil }
        // Command-line tools have no app bundle to be missing.
        if name.lowercased().hasSuffix(".cli") { return nil }
        guard isReverseDNS(name) else { return nil }
        return Parsed(identifier: name, team: team, isGroup: isGroup)
    }

    static func isTeamID(_ text: String) -> Bool {
        text.count == 10 && text.allSatisfy { ($0.isASCII && $0.isUppercase) || ($0.isASCII && $0.isNumber) }
    }

    /// At least three dot-separated components, starting with a short alphabetic top-level domain.
    static func isReverseDNS(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 3, let first = parts.first, (2...6).contains(first.count),
              first.allSatisfy({ $0.isASCII && $0.isLetter }) else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
    }

    static func isProtected(_ identifier: String) -> Bool {
        let lowered = identifier.lowercased()
        return protectedPrefixes.contains { lowered.hasPrefix($0) }
    }

    static func vendor(of identifier: String) -> String? {
        let parts = identifier.lowercased().split(separator: ".")
        guard parts.count >= 2 else { return nil }
        let vendor = "\(parts[0]).\(parts[1])"
        return genericVendors.contains(vendor) ? nil : vendor
    }

    // MARK: Ownership

    /// True when an installed app, helper or agent owns the identifier, is owned by it, or Launch Services knows an app for it.
    func isOwned(_ identifier: String) -> Bool {
        let lowered = identifier.lowercased()
        let parts = lowered.split(separator: ".")
        // `com.vendor.app` owns `com.vendor.app.helper`, `com.vendor.app.ShipIt` and so on.
        for count in stride(from: parts.count, through: 2, by: -1) {
            let prefix = parts.prefix(count).joined(separator: ".")
            if known.contains(prefix) { return true }
        }
        // Data named `com.vendor.app` while `com.vendor.app.mac` is installed is treated as that app's.
        if knownList.contains(where: { $0.hasPrefix(lowered + ".") }) { return true }
        for count in stride(from: parts.count, through: 3, by: -1)
        where isInstalledElsewhere(parts.prefix(count).joined(separator: ".")) {
            return true
        }
        return false
    }

    func sharesVendor(_ identifier: String) -> Bool {
        Self.vendor(of: identifier).map(vendors.contains) ?? false
    }

    /// Classifies one entry of a ~/Library folder. Returns nil when it must be left alone.
    /// - Parameter metadataIdentifier: the bundle identifier recorded in a container's metadata, which wins over the folder name.
    func evaluate(_ entryName: String, location: LeftoverLocation, metadataIdentifier: String? = nil) -> Verdict? {
        var parsed: Parsed?
        if let metadataIdentifier, !metadataIdentifier.isEmpty {
            parsed = Self.parse(metadataIdentifier, location: location)
            if location == .groupContainers, parsed?.team == nil { parsed?.team = Self.parse(entryName, location: location)?.team }
        } else {
            parsed = Self.parse(entryName, location: location)
        }
        guard let parsed, !isOwned(parsed.identifier) else { return nil }
        let identifier = parsed.identifier
        if parsed.isGroup {
            let team = parsed.team
            // Group containers are shared between a developer's apps and named after the group, not an app.
            if let team, teams.contains(team.uppercased()) { return nil }
            if sharesVendor(identifier) { return nil }
            return Verdict(identifier: identifier, selected: false, reason: .groupContainer)
        }
        if sharesVendor(identifier) {
            return Verdict(identifier: identifier, selected: false, reason: .sameVendor)
        }
        return Verdict(identifier: identifier, selected: location.selectedByDefault, reason: .noApp)
    }
}

// MARK: - Scanner

enum LeftoverScanner {
    struct Found: Sendable {
        let path: String
        let location: LeftoverLocation
        let verdict: OrphanMatcher.Verdict
    }

    static func scan(report: @escaping ProgressReport, cancel: CancelFlag) -> [CleanCategory] {
        report("Listing installed applications…")
        let matcher = liveMatcher()
        guard !cancel.isCancelled else { return [] }
        let found = findOrphans(matcher: matcher, report: report, cancel: cancel)
        guard !cancel.isCancelled else { return [] }
        return categories(from: found, report: report, cancel: cancel)
    }

    /// Walks the ~/Library folders and returns every entry the matcher flags.
    static func findOrphans(matcher: OrphanMatcher, library: (LeftoverLocation) -> String = { $0.path },
                            report: ProgressReport = { _ in }, cancel: CancelFlag = CancelFlag()) -> [Found] {
        var found: [Found] = []
        for location in LeftoverLocation.allCases {
            if cancel.isCancelled { break }
            report("Checking ~/Library/\(location.rawValue)")
            for path in FS.children(of: library(location)) {
                let name = (path as NSString).lastPathComponent
                var metadata: String?
                if location == .containers || location == .groupContainers {
                    metadata = containerIdentifier(path)
                }
                if let verdict = matcher.evaluate(name, location: location, metadataIdentifier: metadata) {
                    found.append(Found(path: path, location: location, verdict: verdict))
                }
            }
        }
        return found
    }

    /// One category per identifier, holding every place that identifier left data.
    private static func categories(from found: [Found], report: ProgressReport, cancel: CancelFlag) -> [CleanCategory] {
        let grouped = Dictionary(grouping: found) { $0.verdict.key }
        var categories: [CleanCategory] = []
        for (key, entries) in grouped {
            if cancel.isCancelled { return [] }
            let identifier = entries[0].verdict.identifier
            report("Measuring \(identifier)")
            var items: [CleanItem] = []
            for entry in entries where FS.exists(entry.path) && !Prefs.isExcluded(entry.path) {
                let date = FS.modified(entry.path)
                items.append(CleanItem(
                    path: entry.path,
                    name: entry.location.rawValue,
                    detail: Fmt.tilde(entry.path) + (date.map { " · modified " + Fmt.date($0) } ?? ""),
                    size: FS.size(of: entry.path, cancel: cancel),
                    selected: entry.verdict.selected,
                    date: date))
            }
            guard !items.isEmpty else { continue }
            items.sort { $0.size > $1.size }
            let lastUsed = items.compactMap(\.date).max()
            let when = lastUsed.map { " Last modified \(Fmt.date($0)) (\(Fmt.ago($0)))." } ?? ""
            let reasons = Set(entries.map(\.verdict.reason))
            var warning: String?
            if reasons.contains(.sameVendor), let vendor = OrphanMatcher.vendor(of: identifier) {
                warning = "Other apps from \(vendor) are installed and may share this data. Nothing here is selected for you."
            } else if reasons.contains(.groupContainer) {
                warning = "Group containers are shared between a developer's apps. Check that you no longer use any of them."
            }
            categories.append(CleanCategory(
                id: "leftover:" + key,
                title: identifier,
                icon: "app.dashed",
                detail: "No installed app uses \(identifier).\(when)",
                warning: warning,
                items: items))
        }
        return categories.sorted { $0.size > $1.size }
    }

    /// The bundle identifier containermanagerd recorded for a sandbox or group container.
    static func containerIdentifier(_ path: String) -> String? {
        let metadata = path + "/.com.apple.containermanagerd.metadata.plist"
        guard let data = FileManager.default.contents(atPath: metadata),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["MCMMetadataIdentifier"] as? String
    }

    // MARK: What counts as installed

    /// A matcher fed with everything installed or running on this Mac.
    static func liveMatcher() -> OrphanMatcher {
        let bundles = installedBundlePaths()
        var identifiers = Set<String>()
        var teams = Set<String>()
        for path in bundles {
            guard let id = Bundle(path: path)?.bundleIdentifier else { continue }
            identifiers.insert(id)
            for nested in nestedBundleIdentifiers(path) { identifiers.insert(nested) }
            if let team = teamIdentifier(path) { teams.insert(team) }
        }
        for app in NSWorkspace.shared.runningApplications {
            if let id = app.bundleIdentifier { identifiers.insert(id) }
        }
        if let own = Bundle.main.bundleIdentifier { identifiers.insert(own) }
        identifiers.formUnion(launchdIdentifiers())
        identifiers.formUnion(receiptIdentifiers())
        return OrphanMatcher(knownIdentifiers: identifiers, teamIDs: teams, isInstalledElsewhere: launchServicesKnows)
    }

    /// Apps in the usual folders and one level of subfolders (e.g. /Applications/Setapp).
    static func installedBundlePaths() -> [String] {
        var paths = AppCatalog.installedApps().map(\.path)
        for directory in ["/Applications", FS.home + "/Applications", "/Library/Application Support"] {
            for child in FS.children(of: directory) where !child.hasSuffix(".app") && FS.isDirectory(child) {
                paths += FS.children(of: child).filter { $0.hasSuffix(".app") }
            }
        }
        return paths
    }

    /// Identifiers of extensions, login items and helpers shipped inside an app.
    private static func nestedBundleIdentifiers(_ appPath: String) -> [String] {
        let folders = ["PlugIns", "Library/LoginItems", "Library/LaunchServices", "Helpers", "XPCServices",
                       "Frameworks", "Library/SystemExtensions", "Library/Helpers", "MacOS"]
        var result: [String] = []
        for folder in folders {
            for path in FS.children(of: appPath + "/Contents/" + folder)
            where [".app", ".appex", ".xpc", ".systemextension"].contains(where: path.hasSuffix) {
                if let id = Bundle(path: path)?.bundleIdentifier { result.append(id) }
            }
        }
        return result
    }

    private static func teamIdentifier(_ path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Labels and associated bundle identifiers of every launch agent and daemon.
    static func launchdIdentifiers() -> Set<String> {
        var result = Set<String>()
        for directory in [FS.home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"] {
            for path in FS.children(of: directory) where path.hasSuffix(".plist") {
                result.insert(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
                guard let plist = NSDictionary(contentsOfFile: path) as? [String: Any] else { continue }
                if let label = plist["Label"] as? String { result.insert(label) }
                if let one = plist["AssociatedBundleIdentifiers"] as? String { result.insert(one) }
                if let many = plist["AssociatedBundleIdentifiers"] as? [String] { result.formUnion(many) }
            }
        }
        return result
    }

    /// Installer package receipts: command-line tools and drivers installed without an app.
    private static func receiptIdentifiers() -> Set<String> {
        Set(FS.children(of: "/var/db/receipts").compactMap { path -> String? in
            let name = (path as NSString).lastPathComponent
            guard name.hasSuffix(".plist") else { return nil }
            return (name as NSString).deletingPathExtension
        }.filter { !OrphanMatcher.isProtected($0) })
    }

    /// Asks Launch Services for an app with this identifier anywhere on disk, ignoring the Trash.
    @Sendable static func launchServicesKnows(_ identifier: String) -> Bool {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier).contains { url in
            !url.path.contains("/.Trash/") && FS.exists(url.path)
        }
    }
}
