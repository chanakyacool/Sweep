import Foundation
import SwiftUI

// MARK: - Shared shape for things removed by running a tool rather than deleting a file

struct ToolItem: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let size: Int64
    var selected: Bool
    /// Executable followed by its arguments; running it removes the item.
    let removal: [String]
}

struct ToolGroup: Identifiable, Sendable {
    let id: String
    let title: String
    let icon: String
    let detail: String
    var items: [ToolItem] = []

    var size: Int64 { items.reduce(0) { $0 + $1.size } }
}

// MARK: - Docker & simulators

enum ContainerScanner {
    struct Result: Sendable {
        var groups: [ToolGroup] = []
        var notes: [String] = []
    }

    static func scan() -> Result {
        var result = Result()
        scanDocker(into: &result)
        scanSimulators(into: &result)
        return result
    }

    /// Parses Docker's human-readable sizes such as "1.25GB", "340MB", "12.4kB" or "0B (virtual 187MB)".
    static func parseSize(_ text: String) -> Int64 {
        let token = text.split(separator: " ").first.map(String.init) ?? ""
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("KB", 1e3), ("B", 1)]
        for (suffix, factor) in units where token.hasSuffix(suffix) {
            return Int64((Double(token.dropLast(suffix.count)) ?? 0) * factor)
        }
        return 0
    }

    private static func scanDocker(into result: inout Result) {
        guard let docker = Shell.which("docker") else {
            result.notes.append("Docker is not installed, so there are no images or volumes to show.")
            return
        }
        let output = Shell.run(docker, ["system", "df", "-v", "--format", "{{json .}}"], timeout: 25, mergeErrors: false)
        guard output.ok, let data = output.text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            result.notes.append("Docker is installed but not running. Start it and rescan to see images, containers and volumes.")
            return
        }
        func rows(_ key: String) -> [[String: Any]] { root[key] as? [[String: Any]] ?? [] }
        func text(_ row: [String: Any], _ key: String) -> String { row[key].map { "\($0)" } ?? "" }

        var images = ToolGroup(id: "images", title: "Docker Images", icon: "shippingbox.fill",
                               detail: "Images no container is using. Untagged ones are selected; pull the others again if you need them.")
        for row in rows("Images") where text(row, "Containers") == "0" {
            let repository = text(row, "Repository"), tag = text(row, "Tag"), id = text(row, "ID")
            let dangling = repository == "<none>"
            images.items.append(ToolItem(id: "image-\(id)", title: dangling ? "Untagged image \(id.prefix(19))" : "\(repository):\(tag)",
                                         detail: "Created \(text(row, "CreatedSince"))", size: parseSize(text(row, "Size")),
                                         selected: dangling, removal: [docker, "rmi", id]))
        }

        var containers = ToolGroup(id: "containers", title: "Stopped Containers", icon: "cube.fill",
                                   detail: "Containers that are not running. Removing one discards anything written inside it.")
        for row in rows("Containers") where text(row, "State") != "running" {
            containers.items.append(ToolItem(id: "container-\(text(row, "ID"))", title: text(row, "Names"),
                                             detail: "\(text(row, "Image")) · \(text(row, "Status"))",
                                             size: parseSize(text(row, "Size")), selected: false,
                                             removal: [docker, "rm", text(row, "ID")]))
        }

        var volumes = ToolGroup(id: "volumes", title: "Unused Volumes", icon: "cylinder.fill",
                                detail: "Volumes not attached to any container. They can hold databases, so nothing is selected for you.")
        for row in rows("Volumes") where text(row, "Links") == "0" {
            let name = text(row, "Name")
            volumes.items.append(ToolItem(id: "volume-\(name)", title: name, detail: "Not attached to a container",
                                          size: parseSize(text(row, "Size")), selected: false,
                                          removal: [docker, "volume", "rm", name]))
        }

        var cache = ToolGroup(id: "cache", title: "Build Cache", icon: "hammer.fill",
                              detail: "Layers cached from image builds. The next build is slower, nothing else changes.")
        let unused = rows("BuildCache").filter { text($0, "InUse") != "true" }
        let cacheSize = unused.reduce(Int64(0)) { $0 + parseSize(text($1, "Size")) }
        if cacheSize > 0 {
            cache.items.append(ToolItem(id: "build-cache", title: "Unused build cache", detail: "\(unused.count) cached layers",
                                        size: cacheSize, selected: true, removal: [docker, "builder", "prune", "-f"]))
        }

        for var group in [images, containers, volumes, cache] where !group.items.isEmpty {
            group.items.sort { $0.size > $1.size }
            result.groups.append(group)
        }
        if images.items.isEmpty && containers.items.isEmpty && volumes.items.isEmpty && cache.items.isEmpty {
            result.notes.append("Docker is running and has nothing unused to remove.")
        }
    }

    private static func scanSimulators(into result: inout Result) {
        guard FS.isDirectory("/Applications/Xcode.app") else {
            result.notes.append("Xcode is not installed, so there are no simulators to manage.")
            return
        }
        let output = Shell.run("/usr/bin/xcrun", ["simctl", "list", "devices", "--json"], timeout: 30, mergeErrors: false)
        guard output.ok, let data = output.text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else {
            result.notes.append("Simulators could not be listed. Open Xcode once to finish its setup.")
            return
        }
        var group = ToolGroup(id: "simulators", title: "Simulator Devices", icon: "iphone",
                              detail: "Each device keeps its own apps and data. Devices for runtimes you no longer have are selected.")
        for (runtime, devices) in runtimes {
            let runtimeName = runtime.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "").replacingOccurrences(of: "-", with: " ")
            for device in devices {
                guard let udid = device["udid"] as? String, let name = device["name"] as? String else { continue }
                let available = device["isAvailable"] as? Bool ?? true
                let size = (device["dataPath"] as? String).map { FS.size(of: $0) } ?? 0
                group.items.append(ToolItem(id: "simulator-\(udid)", title: name,
                                            detail: runtimeName + (available ? "" : " · runtime no longer installed"),
                                            size: size, selected: !available,
                                            removal: ["/usr/bin/xcrun", "simctl", "delete", udid]))
            }
        }
        group.items.sort { $0.size > $1.size }
        if !group.items.isEmpty { result.groups.append(group) }
    }
}

@MainActor
final class ContainersModel: ObservableObject {
    @Published private(set) var groups: [ToolGroup] = []
    @Published private(set) var notes: [String] = []
    @Published private(set) var state: ScanState = .idle
    @Published private(set) var lastOutcome: Remover.Outcome?

    var selected: [ToolItem] { groups.flatMap(\.items).filter(\.selected) }
    var selectedSize: Int64 { selected.reduce(0) { $0 + $1.size } }

    func scan() {
        guard state != .scanning, state != .cleaning else { return }
        state = .scanning
        lastOutcome = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { ContainerScanner.scan() }.value
            groups = result.groups
            notes = result.notes
            state = .ready
        }
    }

    func setSelected(_ selected: Bool, item id: String) {
        for g in groups.indices {
            if let i = groups[g].items.firstIndex(where: { $0.id == id }) { groups[g].items[i].selected = selected }
        }
    }

    func removeSelected() async {
        let items = selected
        guard state == .ready, !items.isEmpty else { return }
        state = .cleaning
        let outcome = await Task.detached(priority: .userInitiated) { () -> Remover.Outcome in
            var outcome = Remover.Outcome()
            var removed: [Remover.Target] = []
            for item in items {
                let result = Shell.run(item.removal[0], Array(item.removal.dropFirst()), timeout: 300)
                if result.ok {
                    outcome.removed += 1
                    outcome.freed += item.size
                    removed.append(Remover.Target(path: item.title, size: item.size))
                } else {
                    outcome.failures.append("\(item.title): \(result.text.split(separator: "\n").last.map(String.init) ?? "failed")")
                }
            }
            History.shared.recordCleanup(section: "Containers & Simulators", targets: removed, outcome: outcome)
            return outcome
        }.value
        state = .ready
        scan()
        lastOutcome = outcome
    }
}

// MARK: - Updater

struct UpdateItem: Identifiable, Sendable {
    enum Kind: String, Sendable {
        case formula = "Homebrew Formulae", cask = "Homebrew Apps", appStore = "App Store"
    }

    var id: String { kind.rawValue + "/" + identifier }
    let identifier: String
    let name: String
    let installed: String
    let latest: String
    let kind: Kind
    var selected = true
}

enum UpdateCatalog {
    struct Result: Sendable {
        var items: [UpdateItem] = []
        var notes: [String] = []
    }

    static func check() -> Result {
        var result = Result()
        if let brew = Shell.which("brew") {
            Shell.run(brew, ["update", "--quiet"], timeout: 180)
            let output = Shell.run(brew, ["outdated", "--json=v2"], timeout: 120, mergeErrors: false)
            if let data = output.text.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result.items += parse(root["formulae"], kind: .formula)
                result.items += parse(root["casks"], kind: .cask)
            } else {
                result.notes.append("Homebrew did not return a list of outdated packages.")
            }
        } else {
            result.notes.append("Homebrew is not installed, so command-line tools and Homebrew apps are not checked.")
        }

        if let mas = Shell.which("mas") {
            // Lines look like: 497799835 Xcode (15.0 -> 15.1)
            for line in Shell.run(mas, ["outdated"], timeout: 120, mergeErrors: false).text.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2, Int(parts[0]) != nil, let open = parts[1].lastIndex(of: "(") else { continue }
                let versions = parts[1][open...].trimmingCharacters(in: CharacterSet(charactersIn: "()")).components(separatedBy: " -> ")
                result.items.append(UpdateItem(identifier: parts[0], name: parts[1][..<open].trimmingCharacters(in: .whitespaces),
                                               installed: versions.first ?? "", latest: versions.last ?? "", kind: .appStore))
            }
        } else {
            result.notes.append("App Store apps are updated by the App Store itself. Install the “mas” tool with Homebrew to update them from here.")
        }
        return result
    }

    private static func parse(_ value: Any?, kind: UpdateItem.Kind) -> [UpdateItem] {
        (value as? [[String: Any]] ?? []).compactMap { entry in
            guard let name = entry["name"] as? String else { return nil }
            let installed = (entry["installed_versions"] as? [String])?.last ?? (entry["installed_versions"] as? String) ?? ""
            return UpdateItem(identifier: name, name: name, installed: installed,
                              latest: entry["current_version"] as? String ?? "", kind: kind,
                              selected: !(entry["pinned"] as? Bool ?? false))
        }
    }

    /// Ids of the Homebrew packages that are still outdated, without refreshing Homebrew first; nil when that is unknown.
    static func outdatedHomebrewIDs() -> Set<String>? {
        guard let brew = Shell.which("brew") else { return nil }
        let output = Shell.run(brew, ["outdated", "--json=v2"], timeout: 120, mergeErrors: false)
        guard let data = output.text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return Set((parse(root["formulae"], kind: .formula) + parse(root["casks"], kind: .cask)).map(\.id))
    }

    /// The command that upgrades one item, or nil when its tool is missing.
    static func upgradeCommand(for item: UpdateItem) -> (tool: String, arguments: [String])? {
        switch item.kind {
        case .formula: Shell.which("brew").map { ($0, ["upgrade", "--formula", item.identifier]) }
        case .cask: Shell.which("brew").map { ($0, ["upgrade", "--cask", item.identifier]) }
        case .appStore: Shell.which("mas").map { ($0, ["upgrade", item.identifier]) }
        }
    }
}

/// Where one item stands while an update runs.
struct UpdateProgress: Equatable, Sendable {
    enum State: Sendable { case queued, running, done, failed, skipped }
    var state: State = .queued
    var fraction: Double = 0
    var status = "Waiting"
}

@MainActor
final class UpdaterModel: ObservableObject {
    enum Phase { case idle, checking, ready, updating }

    /// How many Homebrew apps are upgraded at the same time.
    static let caskConcurrency = 3

    @Published private(set) var items: [UpdateItem] = []
    @Published private(set) var notes: [String] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var log: String?
    @Published private(set) var lastSucceeded: Bool?
    /// Progress of the items in the running (or last) update, by item id.
    @Published private(set) var progress: [String: UpdateProgress] = [:]
    @Published private(set) var queue: [UpdateItem] = []
    @Published private(set) var stopping = false
    /// What runs once the packages are done, such as checking results or cleaning up Homebrew.
    @Published private(set) var activity: String?

    private var running: [StreamingCommand] = []
    /// The command upgrading each item; the items of one batch share it.
    private var runners: [String: StreamingCommand] = [:]
    /// Items the person stopped one by one.
    private var stoppedItems: Set<String> = []
    private var stopRequested = false
    private var transcript: [String] = []

    var selected: [UpdateItem] { items.filter(\.selected) }

    /// Share of the whole update that is finished, from 0 to 1.
    var overallFraction: Double {
        guard !queue.isEmpty else { return 0 }
        let sum = queue.reduce(0.0) { total, item in
            let p = progress[item.id] ?? UpdateProgress()
            return total + (p.state == .queued ? 0 : p.state == .running ? p.fraction : 1)
        }
        return sum / Double(queue.count)
    }

    var finishedCount: Int {
        queue.filter { [.done, .failed, .skipped].contains(progress[$0.id]?.state ?? .queued) }.count
    }

    var runningCount: Int { queue.filter { progress[$0.id]?.state == .running }.count }

    func check() {
        guard phase != .checking, phase != .updating else { return }
        phase = .checking
        queue = []
        progress = [:]
        log = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { UpdateCatalog.check() }.value
            items = result.items
            notes = result.notes
            phase = .ready
        }
    }

    func setSelected(_ selected: Bool, item id: String) {
        guard phase != .updating else { return }
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].selected = selected }
    }

    /// Stops every running upgrade and skips the rest.
    func stop() {
        guard phase == .updating else { return }
        stopRequested = true
        stopping = true
        running.forEach { $0.stop() }
    }

    /// Whether one item can still be stopped on its own: waiting, or running and not yet installed.
    func canStop(_ id: String) -> Bool {
        guard phase == .updating, !stopRequested, !stoppedItems.contains(id), let p = progress[id] else { return false }
        return p.state == .queued || (p.state == .running && p.status != "Installed")
    }

    /// Stops one item. A waiting item is skipped. A running one is stopped; when it shares a `brew upgrade` with other
    /// formulae, that command is stopped and started again for the others that are not installed yet.
    func stop(item id: String) {
        guard canStop(id), let p = progress[id] else { return }
        stoppedItems.insert(id)
        if p.state == .queued {
            progress[id] = UpdateProgress(state: .skipped, fraction: 0, status: "Stopped")
        } else {
            progress[id] = UpdateProgress(state: .skipped, fraction: p.fraction, status: "Stopping…")
            runners[id]?.stop()
        }
    }

    /// Upgrades the selected items in parallel, checks what really changed, retries failures once, then cleans up Homebrew.
    ///
    /// All formulae go to one `brew upgrade`, so Homebrew resolves shared dependencies (the `aws-c-*` libraries behind
    /// `awscli`, for example) once instead of several processes upgrading the same dependency and failing. Homebrew apps run
    /// as separate processes, a few at a time, next to it; App Store apps run one after another next to both.
    func updateSelected() {
        let chosen = selected
        guard phase == .ready, !chosen.isEmpty else { return }
        phase = .updating
        log = nil
        activity = nil
        transcript = []
        stoppedItems = []
        runners = [:]
        stopRequested = false
        stopping = false
        // Apps first, then command-line tools, then the App Store, matching the order on screen.
        let order: [UpdateItem.Kind] = [.cask, .formula, .appStore]
        queue = chosen.sorted { order.firstIndex(of: $0.kind)! < order.firstIndex(of: $1.kind)! }
        progress = Dictionary(uniqueKeysWithValues: queue.map { ($0.id, UpdateProgress()) })

        Task {
            let formulae = queue.filter { $0.kind == .formula }
            let casks = queue.filter { $0.kind == .cask }
            let apps = queue.filter { $0.kind == .appStore }
            // Homebrew installs a batch only once every download in it is done. Formulae from other taps (`owner/tap/name`)
            // often download slowly from their own servers, so each runs on its own and cannot hold up the rest.
            let tapFormulae = formulae.filter { $0.identifier.contains("/") }
            let coreFormulae = formulae.filter { !$0.identifier.contains("/") }

            async let formulaResults = upgradeTogether(coreFormulae)
            async let tapResults = upgradeEach(tapFormulae, concurrency: Self.caskConcurrency)
            async let caskResults = upgradeEach(casks, concurrency: Self.caskConcurrency)
            async let appResults = upgradeEach(apps, concurrency: 1)
            var results = await formulaResults.merging(tapResults) { $1 }
                .merging(caskResults) { $1 }.merging(appResults) { $1 }

            // Exit codes are not the whole story: a batch fails if one package does, and a package can already have been
            // upgraded as another one's dependency. Ask Homebrew what is still outdated instead.
            let brewItems = formulae + casks
            if !brewItems.isEmpty {
                activity = "Checking results…"
                var outdated = await Task.detached { UpdateCatalog.outdatedHomebrewIDs() }.value
                settle(brewItems, results: results, outdated: outdated)

                let retry = brewItems.filter { progress[$0.id]?.state == .failed && !results[$0.id, default: .init()].stopped
                                                && !stoppedItems.contains($0.id) }
                if !retry.isEmpty, !stopRequested {
                    activity = "Retrying \(retry.count) package\(retry.count == 1 ? "" : "s") one at a time…"
                    for item in retry where !stopRequested {
                        results.merge(await upgradeOne(item)) { $1 }
                    }
                    outdated = await Task.detached { UpdateCatalog.outdatedHomebrewIDs() }.value
                    settle(retry, results: results, outdated: outdated)
                }
            }
            settle(apps, results: results, outdated: nil)
            for item in queue where progress[item.id]?.state == .queued || progress[item.id]?.state == .running {
                progress[item.id] = UpdateProgress(state: .skipped, fraction: progress[item.id]?.fraction ?? 0, status: "Skipped")
            }

            if !brewItems.isEmpty, !stopRequested, let brew = Shell.which("brew") {
                activity = "Cleaning up Homebrew…"
                transcript.append("── brew cleanup --prune=all ──")
                let (status, _, lines) = await stream(brew, ["cleanup", "--prune=all"]) { _ in }
                transcript.append(contentsOf: lines)
                if status != 0 { transcript.append("Cleanup finished with exit code \(status).") }
            }

            activity = nil
            log = transcript.joined(separator: "\n")
            // Packages stopped one by one were the person's choice, not a failure.
            lastSucceeded = !stopRequested && queue.allSatisfy {
                progress[$0.id]?.state == .done || (stoppedItems.contains($0.id) && progress[$0.id]?.state == .skipped)
            }
            stopping = false
            phase = .ready
            refreshAfterUpdate()
        }
    }

    // MARK: Running

    struct RunResult: Sendable {
        var status: Int32 = -1
        var stopped = false
        var error: String?
    }

    /// Upgrades all of the items with one command; nothing to do for an empty list.
    private func upgradeTogether(_ items: [UpdateItem]) async -> [String: RunResult] {
        guard let first = items.first, let command = UpdateCatalog.upgradeCommand(for: first) else {
            return missingTool(items)
        }
        var results: [String: RunResult] = [:]
        var remaining = items.filter { !stoppedItems.contains($0.id) }
        while !remaining.isEmpty, !stopRequested {
            let arguments = command.arguments.dropLast() + remaining.map(\.identifier)
            results.merge(await run(remaining, tool: command.tool, arguments: Array(arguments),
                                    title: "brew upgrade (\(remaining.count) formulae)")) { $1 }
            // Stopping one formula stopped the whole command: start it again for the rest that are not installed yet.
            guard remaining.contains(where: { stoppedItems.contains($0.id) }) else { break }
            remaining = remaining.filter { !stoppedItems.contains($0.id) && progress[$0.id]?.status != "Installed" }
        }
        return results
    }

    /// Upgrades the items one per command, up to `concurrency` at a time.
    private func upgradeEach(_ items: [UpdateItem], concurrency: Int) async -> [String: RunResult] {
        var results: [String: RunResult] = [:]
        var pending = items[...]
        await withTaskGroup(of: [String: RunResult].self) { group in
            func startNext() -> Bool {
                guard let item = pending.popFirst() else { return false }
                group.addTask { await self.upgradeOne(item) }
                return true
            }
            for _ in 0..<concurrency { if !startNext() { break } }
            for await finished in group {
                results.merge(finished) { $1 }
                _ = startNext()
            }
        }
        return results
    }

    private func upgradeOne(_ item: UpdateItem) async -> [String: RunResult] {
        if stoppedItems.contains(item.id) { return [:] }
        guard let command = UpdateCatalog.upgradeCommand(for: item) else { return missingTool([item]) }
        return await run([item], tool: command.tool, arguments: command.arguments, title: item.name)
    }

    private func missingTool(_ items: [UpdateItem]) -> [String: RunResult] {
        for item in items {
            progress[item.id] = UpdateProgress(state: .failed, fraction: 0, status: "The tool to update it is not installed")
        }
        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, RunResult(status: -1, stopped: false, error: nil)) })
    }

    /// Runs one command for one or more items, sending each line's progress to the item it is about.
    private func run(_ items: [UpdateItem], tool: String, arguments: [String], title: String) async -> [String: RunResult] {
        if stopRequested { return [:] }
        for item in items {
            progress[item.id] = UpdateProgress(state: .running, fraction: 0, status: "Starting…")
        }

        final class State: @unchecked Sendable {
            let lock = NSLock()
            var router: BrewLineRouter
            var parsers: [String: BrewProgressParser] = [:]
            var errors: [String: String] = [:]
            var lastReport: [String: Date] = [:]
            init(router: BrewLineRouter) { self.router = router }
        }
        let state = State(router: BrewLineRouter(packages: items.map { (name: $0.identifier, id: $0.id) },
                                                 current: items.count == 1 ? items[0].id : nil))
        let showsPercent = Set(items.filter { $0.kind != .appStore }.map(\.id))   // mas prints no sizes

        let (status, _, lines) = await stream(tool, arguments, for: items.map(\.id)) { line in
            let update: (String, UpdateProgress)? = state.lock.withLock {
                guard let id = state.router.route(line) else { return nil }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("Error") { state.errors[id] = trimmed }
                var parser = state.parsers[id] ?? BrewProgressParser()
                let changed = parser.consume(line)
                state.parsers[id] = parser
                // "🍺 /opt/homebrew/Cellar/name/version" means that package is installed, even if others are still going.
                let installed = trimmed.hasPrefix("🍺")
                guard installed || (changed && Date().timeIntervalSince(state.lastReport[id] ?? .distantPast) > 0.1) else { return nil }
                state.lastReport[id] = Date()
                if installed { return (id, UpdateProgress(state: .running, fraction: 0.99, status: "Installed")) }
                return (id, UpdateProgress(state: .running, fraction: showsPercent.contains(id) ? parser.fraction : 0, status: parser.status))
            }
            if let update {
                let (id, value) = update
                Task { @MainActor in
                    // A late report must not overwrite the final state.
                    guard self.progress[id]?.state == .running else { return }
                    self.progress[id] = value
                }
            }
        }
        transcript.append("── \(title) ──")
        transcript.append(contentsOf: lines)

        let errors = state.lock.withLock { state.errors }
        var results: [String: RunResult] = [:]
        for item in items {
            // Without an "Error:" line, Homebrew's last words are the best explanation, such as a question it could not ask.
            let lastWords = lines.last { !$0.hasPrefix("^D") && !$0.hasPrefix("──") }
            // A command stopped for another item of its batch does not count as stopped for this one; it runs again.
            results[item.id] = RunResult(status: status, stopped: stopRequested || stoppedItems.contains(item.id),
                                         error: errors[item.id] ?? (status == 0 ? nil : lastWords))
            // Single-command results are final now; a batch waits for `settle` to ask Homebrew.
            if items.count == 1 { settle([item], results: results, outdated: nil) }
        }
        return results
    }

    /// Runs a command off the main thread and returns its exit status, whether it was stopped, and a readable transcript.
    private func stream(_ tool: String, _ arguments: [String], for ids: [String] = [],
                        onLine: @escaping @Sendable (String) -> Void) async -> (Int32, Bool, [String]) {
        let runner = StreamingCommand()
        running.append(runner)
        for id in ids { runners[id] = runner }
        defer { for id in ids where runners[id] === runner { runners[id] = nil } }
        if stopRequested { runner.stop() }
        final class Lines: @unchecked Sendable {
            let lock = NSLock()
            var all: [String] = []
        }
        let lines = Lines()
        let status = await Task.detached(priority: .userInitiated) {
            runner.run(tool, arguments, timeout: 3_600, extraEnvironment: ["HOMEBREW_DOWNLOAD_CONCURRENCY": "auto"]) { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                lines.lock.withLock {
                    // Keep the transcript readable: skip spinner redraws and repeats.
                    if !trimmed.isEmpty, let first = trimmed.unicodeScalars.first, !(0x2800...0x28FF).contains(first.value),
                       trimmed != lines.all.last {
                        lines.all.append(trimmed)
                    }
                }
                onLine(line)
            }
        }.value
        running.removeAll { $0 === runner }
        return (status, runner.wasStopped, lines.lock.withLock { lines.all })
    }

    /// Gives each item its final state. With `outdated`, an item counts as updated exactly when Homebrew no longer lists it.
    private func settle(_ items: [UpdateItem], results: [String: RunResult], outdated: Set<String>?) {
        for item in items {
            guard let result = results[item.id] else { continue }
            let fraction = progress[item.id]?.fraction ?? 0
            let updated = outdated.map { !$0.contains(item.id) } ?? (result.status == 0)
            // Updated wins over stopped: a stopped package may still have been upgraded as another one's dependency.
            if updated {
                progress[item.id] = UpdateProgress(state: .done, fraction: 1, status: "Updated to \(item.latest)")
            } else if result.stopped {
                progress[item.id] = UpdateProgress(state: .skipped, fraction: fraction, status: "Stopped")
            } else if outdated != nil || result.status != 0 {
                let reason = result.error ?? (result.status == 0 ? "Still outdated after the update" : "Failed (exit code \(result.status))")
                progress[item.id] = UpdateProgress(state: .failed, fraction: fraction, status: reason)
            }
        }
    }

    /// Re-checks without hiding the results of the update that just finished.
    private func refreshAfterUpdate() {
        Task {
            let result = await Task.detached(priority: .userInitiated) { UpdateCatalog.check() }.value
            guard phase == .ready else { return }
            let finished = Set(queue.filter { progress[$0.id]?.state == .done }.map(\.id))
            items = result.items.filter { !finished.contains($0.id) }
            notes = result.notes
        }
    }
}
