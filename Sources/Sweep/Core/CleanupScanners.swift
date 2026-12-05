import AppKit
import Foundation

// MARK: - Shared model

/// One removable file or folder found by a scanner.
struct CleanItem: Identifiable, Sendable {
    var id: String { path }
    let path: String
    let name: String
    var detail: String = ""
    var size: Int64 = 0
    var selected: Bool
    var date: Date? = nil
}

/// A group of related removable items, e.g. "User Caches".
struct CleanCategory: Identifiable, Sendable {
    let id: String
    let title: String
    let icon: String
    let detail: String
    /// Items are deleted outright instead of being moved to the Trash (used for the Trash itself).
    var deletesPermanently = false
    var warning: String? = nil
    var items: [CleanItem] = []

    var size: Int64 { items.reduce(0) { $0 + $1.size } }
    var selectedSize: Int64 { items.reduce(0) { $0 + ($1.selected ? $1.size : 0) } }
    var selectedCount: Int { items.reduce(0) { $0 + ($1.selected ? 1 : 0) } }
}

typealias ProgressReport = @Sendable (String) -> Void

/// Builds categories from candidate paths, measuring each and dropping empty or excluded ones.
private struct CategoryBuilder {
    let report: ProgressReport
    let cancel: CancelFlag
    private(set) var categories: [CleanCategory] = []

    init(report: @escaping ProgressReport, cancel: CancelFlag) {
        self.report = report
        self.cancel = cancel
    }

    struct Candidate {
        let path: String
        var selected = true
        var name: String? = nil
        var detail: String? = nil
    }

    mutating func add(_ category: CleanCategory, _ candidates: [Candidate]) {
        guard !cancel.isCancelled else { return }
        report(category.title)
        var seen = Set<String>()
        let present = candidates.filter {
            seen.insert($0.path).inserted && FS.exists($0.path) && !Prefs.isExcluded($0.path)
        }
        let cancel = self.cancel
        let measured: [CleanItem?] = concurrentMap(present) { candidate in
            if cancel.isCancelled { return nil }
            let size = FS.size(of: candidate.path, cancel: cancel)
            guard size > 0 else { return nil }
            return CleanItem(
                path: candidate.path,
                name: candidate.name ?? (candidate.path as NSString).lastPathComponent,
                detail: candidate.detail ?? Fmt.tilde((candidate.path as NSString).deletingLastPathComponent),
                size: size,
                selected: candidate.selected,
                date: FS.modified(candidate.path))
        }
        if cancel.isCancelled { return }
        var result = category
        result.items = measured.compactMap { $0 }.sorted { $0.size > $1.size }
        if !result.items.isEmpty { categories.append(result) }
    }
}

/// Maps `items` on up to `width` threads, keeping input order. Sizing folders is I/O bound,
/// so a handful of concurrent walks finishes well ahead of one at a time.
func concurrentMap<T, R>(_ items: [T], width: Int = 6, _ transform: (T) -> R) -> [R] {
    guard items.count > 1, width > 1 else { return items.map(transform) }
    var results = [R?](repeating: nil, count: items.count)
    let lock = NSLock()
    var next = 0
    results.withUnsafeMutableBufferPointer { buffer in
        DispatchQueue.concurrentPerform(iterations: min(width, items.count)) { _ in
            while true {
                lock.lock()
                let index = next
                next += 1
                lock.unlock()
                guard index < items.count else { return }
                buffer[index] = transform(items[index])   // each index is written by exactly one thread
            }
        }
    }
    return results.map { $0! }
}

private typealias Candidate = CategoryBuilder.Candidate

private func childCandidates(_ directory: String, selected: (String) -> Bool = { _ in true }) -> [Candidate] {
    FS.children(of: directory).map { Candidate(path: $0, selected: selected(($0 as NSString).lastPathComponent)) }
}

// MARK: - System junk

enum JunkScanner {
    static func scan(report: @escaping ProgressReport, cancel: CancelFlag) -> [CleanCategory] {
        let home = FS.home
        let library = home + "/Library"
        var builder = CategoryBuilder(report: report, cancel: cancel)

        // Apple's own caches are listed but left unselected: they regenerate, yet clearing them buys little.
        builder.add(
            CleanCategory(id: "caches", title: "User Caches", icon: "internaldrive",
                          detail: "Temporary data apps keep to launch and load faster. Apps rebuild it as needed."),
            childCandidates(library + "/Caches") { !$0.hasPrefix("com.apple.") && $0 != "CloudKit" && $0 != "FamilyCircle" })

        builder.add(
            CleanCategory(id: "logs", title: "Logs & Reports", icon: "doc.text",
                          detail: "Diagnostic logs and crash reports written by apps and the system."),
            childCandidates(library + "/Logs"))

        builder.add(
            CleanCategory(id: "xcode", title: "Xcode", icon: "hammer",
                          detail: "Build products, device support files and simulator caches. Xcode recreates what it needs."),
            childCandidates(library + "/Developer/Xcode/DerivedData")
                + childCandidates(library + "/Developer/Xcode/iOS DeviceSupport")
                + childCandidates(library + "/Developer/Xcode/watchOS DeviceSupport")
                + [Candidate(path: library + "/Developer/CoreSimulator/Caches")]
                + childCandidates(library + "/Developer/Xcode/Archives") { _ in false })

        builder.add(
            CleanCategory(id: "packages", title: "Package Caches", icon: "shippingbox",
                          detail: "Downloaded packages cached by npm, Yarn, pnpm, Gradle, Cargo, Go, CocoaPods and others."),
            [
                Candidate(path: home + "/.npm/_cacache", name: "npm cache"),
                Candidate(path: home + "/.npm/_npx", name: "npx cache"),
                Candidate(path: home + "/.yarn/cache", name: "Yarn cache"),
                Candidate(path: library + "/pnpm/store", name: "pnpm store"),
                Candidate(path: home + "/.bun/install/cache", name: "Bun cache"),
                Candidate(path: home + "/.gradle/caches", name: "Gradle caches"),
                Candidate(path: home + "/.cargo/registry/cache", name: "Cargo registry cache"),
                Candidate(path: home + "/.cocoapods/repos", name: "CocoaPods specs"),
                Candidate(path: home + "/.pub-cache", selected: false, name: "Dart pub cache"),
                Candidate(path: home + "/.m2/repository", selected: false, name: "Maven repository"),
                Candidate(path: home + "/go/pkg/mod", selected: false, name: "Go module cache"),
                Candidate(path: home + "/.terraform.d/plugin-cache", name: "Terraform plugin cache"),
                Candidate(path: home + "/.kube/cache", name: "kubectl cache"),
                Candidate(path: home + "/.kube/http-cache", name: "kubectl HTTP cache"),
            ] + childCandidates(home + "/.cache"))

        builder.add(
            CleanCategory(id: "downloads", title: "Installers & Downloads", icon: "arrow.down.circle",
                          detail: "Disk images, packages and unfinished downloads left in Downloads and on the Desktop."),
            (FS.children(of: home + "/Downloads") + FS.children(of: home + "/Desktop")).compactMap { path in
                let ext = (path as NSString).pathExtension.lowercased()
                if ["crdownload", "download", "part", "partial"].contains(ext) { return Candidate(path: path) }
                if ["dmg", "pkg", "mpkg", "iso", "xip"].contains(ext) { return Candidate(path: path, selected: false) }
                return nil
            })

        // Screenshots and screen recordings older than a month, wherever macOS is set to save them.
        let screenshotFolder = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
            .map { ($0 as NSString).expandingTildeInPath } ?? home + "/Desktop"
        let monthAgo = Date().addingTimeInterval(-30 * 86_400)
        builder.add(
            CleanCategory(id: "screenshots", title: "Old Screenshots", icon: "camera.viewfinder",
                          detail: "Screenshots and screen recordings more than 30 days old. Nothing is selected for you."),
            Set([screenshotFolder, home + "/Desktop"]).flatMap { FS.children(of: $0) }.compactMap { path in
                let name = (path as NSString).lastPathComponent
                guard name.hasPrefix("Screenshot ") || name.hasPrefix("Screen Shot ") || name.hasPrefix("Screen Recording "),
                      let modified = FS.modified(path), modified < monthAgo else { return nil }
                return Candidate(path: path, selected: false, detail: "Taken " + Fmt.ago(modified))
            })

        builder.add(
            CleanCategory(id: "mail", title: "Mail Attachments", icon: "paperclip",
                          detail: "Local copies of attachments you opened in Mail. The originals stay in your mailbox."),
            childCandidates(library + "/Containers/com.apple.mail/Data/Library/Mail Downloads"))

        builder.add(
            CleanCategory(id: "backups", title: "iOS Device Backups", icon: "iphone",
                          detail: "Local iPhone and iPad backups. Remove only backups you no longer need."),
            childCandidates(library + "/Application Support/MobileSync/Backup") { _ in false })

        builder.add(
            CleanCategory(id: "trash", title: "Trash", icon: "trash",
                          detail: "Items already in the Trash. Emptying it deletes them permanently.",
                          deletesPermanently: true),
            childCandidates(home + "/.Trash"))

        return builder.categories
    }
}

// MARK: - Privacy

enum PrivacyScanner {
    private struct Browser {
        let name: String
        let bundleID: String
        let profileRoot: String?   // Chromium "User Data" directory
        let cacheRoot: String?
    }

    static func scan(report: @escaping ProgressReport, cancel: CancelFlag) -> [CleanCategory] {
        let home = FS.home
        let library = home + "/Library"
        let support = library + "/Application Support"
        var builder = CategoryBuilder(report: report, cancel: cancel)

        func runningWarning(_ name: String, _ bundleID: String) -> String? {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
                ? nil : "\(name) is running. Quit it before cleaning so the data is not rewritten."
        }

        // Safari
        let safariData = library + "/Containers/com.apple.Safari/Data/Library"
        builder.add(
            CleanCategory(id: "safari", title: "Safari", icon: "safari",
                          detail: "Browsing history, cookies, cache and session data. Requires Full Disk Access.",
                          warning: runningWarning("Safari", "com.apple.Safari")),
            [
                Candidate(path: library + "/Safari/History.db", selected: false, name: "History"),
                Candidate(path: library + "/Safari/History.db-wal", selected: false, name: "History (journal)"),
                Candidate(path: library + "/Safari/Downloads.plist", selected: false, name: "Download list"),
                Candidate(path: library + "/Safari/LastSession.plist", selected: false, name: "Last session"),
                Candidate(path: safariData + "/Cookies/Cookies.binarycookies", selected: false, name: "Cookies"),
                Candidate(path: safariData + "/Caches", selected: false, name: "Cache"),
                Candidate(path: library + "/Caches/com.apple.Safari", selected: false, name: "Cache (legacy)"),
            ])

        // Chromium family
        let chromium = [
            Browser(name: "Google Chrome", bundleID: "com.google.Chrome", profileRoot: support + "/Google/Chrome", cacheRoot: library + "/Caches/Google/Chrome"),
            Browser(name: "Microsoft Edge", bundleID: "com.microsoft.edgemac", profileRoot: support + "/Microsoft Edge", cacheRoot: library + "/Caches/Microsoft Edge"),
            Browser(name: "Brave", bundleID: "com.brave.Browser", profileRoot: support + "/BraveSoftware/Brave-Browser", cacheRoot: library + "/Caches/BraveSoftware/Brave-Browser"),
            Browser(name: "Arc", bundleID: "company.thebrowser.Browser", profileRoot: support + "/Arc/User Data", cacheRoot: library + "/Caches/Arc/User Data"),
            Browser(name: "Vivaldi", bundleID: "com.vivaldi.Vivaldi", profileRoot: support + "/Vivaldi", cacheRoot: library + "/Caches/Vivaldi"),
        ]
        for browser in chromium {
            guard let root = browser.profileRoot, FS.isDirectory(root) else { continue }
            var candidates: [Candidate] = []
            let profiles = FS.children(of: root).filter {
                let name = ($0 as NSString).lastPathComponent
                return name == "Default" || name.hasPrefix("Profile ")
            }
            for profile in profiles {
                let label = (profile as NSString).lastPathComponent
                let files: [(String, String)] = [
                    ("History", "History"), ("History-journal", "History (journal)"),
                    ("Cookies", "Cookies"), ("Network/Cookies", "Cookies"),
                    ("Top Sites", "Top sites"), ("Visited Links", "Visited links"),
                    ("Sessions", "Open tabs & sessions"),
                    ("Code Cache", "Code cache"), ("GPUCache", "GPU cache"),
                    ("Service Worker/CacheStorage", "Site storage cache"),
                ]
                for (relative, title) in files {
                    candidates.append(Candidate(path: "\(profile)/\(relative)", selected: false,
                                                name: title, detail: "Profile: \(label)"))
                }
                if let cacheRoot = browser.cacheRoot {
                    candidates.append(Candidate(path: "\(cacheRoot)/\(label)", selected: false,
                                                name: "Cache", detail: "Profile: \(label)"))
                }
            }
            builder.add(
                CleanCategory(id: browser.bundleID, title: browser.name, icon: "globe",
                              detail: "Browsing history, cookies, sessions and caches for each profile.",
                              warning: runningWarning(browser.name, browser.bundleID)),
                candidates)
        }

        // Firefox: places.sqlite also holds bookmarks, so history is deliberately not offered.
        var firefox: [Candidate] = []
        for profile in FS.children(of: support + "/Firefox/Profiles") {
            let label = (profile as NSString).lastPathComponent
            firefox.append(Candidate(path: profile + "/cookies.sqlite", selected: false, name: "Cookies", detail: "Profile: \(label)"))
            firefox.append(Candidate(path: profile + "/sessionstore-backups", selected: false, name: "Session backups", detail: "Profile: \(label)"))
            firefox.append(Candidate(path: library + "/Caches/Firefox/Profiles/\(label)", selected: false, name: "Cache", detail: "Profile: \(label)"))
        }
        builder.add(
            CleanCategory(id: "firefox", title: "Firefox", icon: "globe",
                          detail: "Cookies, session backups and caches. History is kept because it shares a file with bookmarks.",
                          warning: runningWarning("Firefox", "org.mozilla.firefox")),
            firefox)

        builder.add(
            CleanCategory(id: "recents", title: "Recent Items", icon: "clock.arrow.circlepath",
                          detail: "Lists of recently opened documents, apps and servers shown in menus and the Dock."),
            childCandidates(support + "/com.apple.sharedfilelist") { _ in false })

        builder.add(
            CleanCategory(id: "shell", title: "Terminal History", icon: "terminal",
                          detail: "Command history kept by your shells. It can contain pasted secrets."),
            [
                Candidate(path: home + "/.zsh_history", selected: false, name: "zsh history", detail: "~"),
                Candidate(path: home + "/.bash_history", selected: false, name: "bash history", detail: "~"),
                Candidate(path: home + "/.zsh_sessions", selected: false, name: "zsh session files", detail: "~"),
                Candidate(path: home + "/.python_history", selected: false, name: "Python history", detail: "~"),
                Candidate(path: home + "/.node_repl_history", selected: false, name: "Node REPL history", detail: "~"),
                Candidate(path: home + "/.psql_history", selected: false, name: "psql history", detail: "~"),
                Candidate(path: home + "/.mysql_history", selected: false, name: "MySQL history", detail: "~"),
                Candidate(path: home + "/.lesshst", selected: false, name: "less history", detail: "~"),
            ])

        builder.add(
            CleanCategory(id: "quicklook", title: "Quick Look Thumbnails", icon: "eye",
                          detail: "Cached previews, which can reveal the contents of files you have since deleted."),
            [Candidate(path: library + "/Caches/com.apple.QuickLook.thumbnailcache", selected: false, name: "Thumbnail cache")])

        return builder.categories
    }
}

// MARK: - Developer project artifacts

enum DevJunkScanner {
    fileprivate struct Rule {
        let category: String
        /// Returns true when `name` inside `parent` is a regenerable artifact directory.
        let matches: (_ name: String, _ parent: String) -> Bool
    }

    private static func has(_ parent: String, _ files: String...) -> Bool {
        files.contains { FS.exists("\(parent)/\($0)") }
    }

    fileprivate static let rules: [Rule] = [
        Rule(category: "node") { name, _ in name == "node_modules" },
        Rule(category: "python") { name, parent in
            (name == ".venv" || name == "venv" || name == "env") && FS.exists("\(parent)/\(name)/pyvenv.cfg")
        },
        Rule(category: "python") { name, _ in name == ".tox" || name == ".mypy_cache" || name == ".pytest_cache" || name == ".ruff_cache" },
        Rule(category: "terraform") { name, _ in name == ".terraform" || name == ".terragrunt-cache" },
        Rule(category: "build") { name, parent in name == "target" && has(parent, "Cargo.toml", "pom.xml") },
        Rule(category: "build") { name, parent in name == "build" && has(parent, "build.gradle", "build.gradle.kts", "pubspec.yaml", "CMakeLists.txt") },
        Rule(category: "build") { name, parent in name == ".build" && has(parent, "Package.swift") },
        Rule(category: "build") { name, parent in name == "Pods" && has(parent, "Podfile") },
        Rule(category: "build") { name, _ in name == "DerivedData" || name == ".gradle" || name == ".dart_tool" },
        Rule(category: "web") { name, parent in
            [".next", ".nuxt", ".turbo", ".parcel-cache", ".svelte-kit", ".angular"].contains(name) && has(parent, "package.json")
        },
    ]

    private static let templates: [CleanCategory] = [
        CleanCategory(id: "node", title: "Node Modules", icon: "cube.box",
                      detail: "Installed dependencies. Restore them any time with npm, Yarn or pnpm install."),
        CleanCategory(id: "python", title: "Python Environments", icon: "chevron.left.forwardslash.chevron.right",
                      detail: "Virtual environments and tool caches. Recreate them from your requirements file."),
        CleanCategory(id: "terraform", title: "Terraform & Terragrunt", icon: "square.stack.3d.up",
                      detail: "Downloaded providers and modules. `terraform init` restores them."),
        CleanCategory(id: "build", title: "Build Output", icon: "hammer",
                      detail: "Compiled products from Swift, Rust, Gradle, Maven, Flutter and CocoaPods projects."),
        CleanCategory(id: "web", title: "Web Framework Caches", icon: "globe",
                      detail: "Build caches from Next.js, Nuxt, Turborepo, SvelteKit and similar tools."),
    ]

    /// Top-level home folders that never hold projects.
    fileprivate static let skippedTopLevel: Set<String> = ["Library", "Applications", "Pictures", "Music", "Movies", "Public"]

    static func scan(report: @escaping ProgressReport, cancel: CancelFlag) -> [CleanCategory] {
        let walk = HomeScanner.walk(developer: cancel, largeFiles: nil, report: report)
        return categorize(walk.developer, report: report, cancel: cancel)
    }

    /// Measures the artifact folders a walk found (category id to paths) and groups them into categories.
    static func categorize(_ found: [String: [String]], report: ProgressReport, cancel: CancelFlag) -> [CleanCategory] {
        var result: [CleanCategory] = []
        for template in templates {
            guard !cancel.isCancelled, let paths = found[template.id] else { continue }
            report(template.title)
            let items: [CleanItem?] = concurrentMap(paths) { path in
                if cancel.isCancelled { return nil }
                let size = FS.size(of: path, cancel: cancel)
                guard size > 0 else { return nil }
                let project = (path as NSString).deletingLastPathComponent
                let touched = projectLastTouched(project)
                return CleanItem(
                    path: path,
                    name: (project as NSString).lastPathComponent + "/" + (path as NSString).lastPathComponent,
                    detail: Fmt.tilde(project) + " · project last changed " + Fmt.ago(touched),
                    size: size, selected: false, date: touched)
            }
            var category = template
            category.items = items.compactMap { $0 }.sorted { $0.size > $1.size }
            if !category.items.isEmpty { result.append(category) }
        }
        return result
    }

    /// Newest modification time among a project's own top-level files, ignoring the artifacts themselves.
    private static func projectLastTouched(_ project: String) -> Date {
        let artifacts: Set<String> = ["node_modules", ".venv", "venv", "env", ".terraform", "target", "build", ".build", "Pods", ".next", ".gradle"]
        let dates = FS.children(of: project)
            .filter { !artifacts.contains(($0 as NSString).lastPathComponent) }
            .compactMap(FS.modified)
        return dates.max() ?? FS.modified(project) ?? Date()
    }
}

// MARK: - Shared home walk

/// One pass over the home folder that applies the Developer artifact rules and the large-file rule together,
/// so Smart Scan reads the tree once instead of twice.
///
/// Each rule set keeps its own pruning. Developer skips hidden folders, packages, media and app folders,
/// anything deeper than 9 levels and the inside of artifact folders; Large Files skips hidden folders, packages,
/// `~/Library` and `~/Applications`. Excluded folders are skipped by both. Otherwise a subtree is pruned only
/// when every active rule set would prune it; below that point the walk remembers where Developer stopped looking.
enum HomeScanner {
    struct Walk: Sendable {
        /// Artifact folders by Developer category id, in walk order.
        var developer: [String: [String]] = [:]
        /// Large files, biggest first.
        var largeFiles: [FileHit] = []
    }

    /// Runs the Developer and Large Files scans over the home folder in one walk.
    static func scan(minimumLargeFile: Int64, report: @escaping ProgressReport, cancel: CancelFlag)
        -> (developer: [CleanCategory], largeFiles: [FileHit]) {
        let found = walk(developer: cancel, largeFiles: (minimumLargeFile, cancel), report: report)
        return (DevJunkScanner.categorize(found.developer, report: report, cancel: cancel), found.largeFiles)
    }

    /// Walks `root`, collecting developer artifacts while `developer` is given and not cancelled, and files of at
    /// least `largeFiles.minimum` bytes while its flag is given and not cancelled. Stops once neither is wanted.
    static func walk(_ root: String = FS.home, developer: CancelFlag?, largeFiles: (minimum: Int64, cancel: CancelFlag)?,
                     report: ProgressReport) -> Walk {
        var result = Walk()
        var developerOn = developer.map { !$0.isCancelled } ?? false
        var largeOn = largeFiles.map { !$0.cancel.isCancelled } ?? false
        let minimum = largeFiles?.minimum ?? .max
        // Level of the directory whose subtree Developer has stopped looking at, while the walk is inside it.
        var developerPrunedAt: Int?
        var entries = 0
        var directories = 0

        FS.walk(root) { kind, entry in
            entries += 1
            if entries % 1_024 == 0 {
                developerOn = developerOn && developer?.isCancelled == false
                largeOn = largeOn && largeFiles?.cancel.isCancelled == false
                if !developerOn && !largeOn { return .stop }
            }
            switch kind {
            case .directory:
                let level = entry.level
                guard level > 0 else { return .proceed }
                if let pruned = developerPrunedAt, level <= pruned { developerPrunedAt = nil }
                directories += 1
                if directories % 512 == 0 { report(Fmt.tilde(entry.path)) }
                // Neither scan reports anything inside an excluded folder.
                let path = entry.path
                if Prefs.isExcluded(path) { return .skip }
                let name = entry.name

                var developerSkips = true
                if developerOn, developerPrunedAt == nil {
                    developerSkips = developerVisit(name: name, level: level, path: path, into: &result.developer)
                }
                // Everything else Large Files prunes, Developer prunes too, so its verdict decides whether
                // the subtree is walked at all.
                let largeSkips = !largeOn || name.hasPrefix(".") || FS.isPackage(name)
                    || (level == 1 && (name == "Library" || name == "Applications"))
                if developerSkips {
                    if largeSkips { return .skip }
                    if developerPrunedAt == nil { developerPrunedAt = level }
                }
                return .proceed
            case .file:
                guard largeOn, entry.size >= minimum, !entry.isDataless else { return .proceed }
                let name = entry.name
                guard !name.hasPrefix(".") else { return .proceed }
                // An APFS clone shares its data, so removing it frees only its private blocks.
                let size = FS.reclaimableSize(path: entry.path, fallback: entry.size)
                result.largeFiles.append(FileHit(path: entry.path, name: name, size: size,
                                                 modified: entry.modified, kindName: FileKind.of(name).rawValue))
                return .proceed
            case .directoryEnd:
                return .proceed
            }
        }
        result.largeFiles.sort { $0.size > $1.size }
        return result
    }

    /// Applies the Developer rules to one directory, recording a match. Returns true when Developer would not descend.
    private static func developerVisit(name: String, level: Int, path: String, into found: inout [String: [String]]) -> Bool {
        if level == 1, DevJunkScanner.skippedTopLevel.contains(name) { return true }
        if level > 9 || FS.isPackage(name) { return true }
        let parent = (path as NSString).deletingLastPathComponent
        if let rule = DevJunkScanner.rules.first(where: { $0.matches(name, parent) }) {
            found[rule.category, default: []].append(path)   // the walk has already ruled out excluded paths
            return true
        }
        // Hidden directories hold tool state rather than projects; nothing below them is of interest.
        return name.hasPrefix(".")
    }
}
