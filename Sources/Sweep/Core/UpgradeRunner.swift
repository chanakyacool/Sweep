import Foundation

// MARK: - Progress parsing

/// Turns Homebrew's terminal output into a fraction and a short status line.
///
/// Under a terminal, Homebrew redraws one line per download, such as
/// `⠲ Bottle python@3.15 (3.15.3)   ####   Downloading 12.3MB/ 20.2MB`, and prints `==>` headings for each stage.
struct BrewProgressParser {
    /// Share of a package's progress bar given to downloading; installing fills the rest.
    static let downloadShare = 0.85

    private(set) var fraction: Double = 0
    private(set) var status = "Starting…"
    private var downloads: [String: (fetched: Double, total: Double)] = [:]
    private var installing = false

    private static let downloadLine = try! NSRegularExpression(
        pattern: #"^(.*?)[\s#]*\b([A-Z][a-z]+)\s+([\d.]+)\s*([KMGT]?B)\s*/\s*(?:([\d.]+)\s*([KMGT]?B)|-+)\s*$"#)
    private static let installStages = ["Pouring", "Installing", "Moving", "Linking", "Purging", "Backing",
                                        "Removing", "Uninstalling", "Running", "Caveats", "Summary", "Artifact"]

    /// Feeds one output line (escape codes already removed). Returns true when the fraction or status changed.
    @discardableResult
    mutating func consume(_ rawLine: String) -> Bool {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return false }
        let before = (fraction, status)

        if line.hasPrefix("==>") {
            let heading = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if Self.installStages.contains(where: heading.hasPrefix) { installing = true }
            status = heading
        } else if let match = Self.downloadLine.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
            func group(_ i: Int) -> String? {
                Range(match.range(at: i), in: line).map { String(line[$0]) }
            }
            let name = Self.cleanName(group(1) ?? "")
            if !name.contains("Manifest"), let fetched = Self.bytes(group(3), group(4)) {
                let total = Self.bytes(group(5), group(6))
                if let total, total > 0 {
                    downloads[name] = (min(fetched, total), total)
                }
                let phase = group(2) ?? ""
                if phase == "Downloading" {
                    let size = total.map { " of \(Self.format($0))" } ?? ""
                    status = "Downloading \(name) — \(Self.format(fetched))\(size)"
                } else if !installing {
                    status = "\(phase) \(name)"
                }
            }
        } else if line.hasPrefix("Error") || line.hasPrefix("Warning") {
            status = line
        }

        let fetched = downloads.values.reduce(0) { $0 + $1.fetched }
        let total = downloads.values.reduce(0) { $0 + $1.total }
        var next = total > 0 ? fetched / total * Self.downloadShare : 0
        if installing { next = max(next, Self.downloadShare) }
        fraction = min(max(fraction, next), 0.99)
        return before.0 != fraction || before.1 != status
    }

    private static func cleanName(_ text: String) -> String {
        var name = text.trimmingCharacters(in: .whitespaces)
        // Drop the spinner (Braille block) or check mark Homebrew puts in front of each line.
        while let first = name.unicodeScalars.first,
              (0x2800...0x28FF).contains(first.value) || first == "✔" || first == "✘" || first == "\u{FE0E}" || first == " " {
            name.unicodeScalars.removeFirst()
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private static func bytes(_ number: String?, _ unit: String?) -> Double? {
        guard let number, let value = Double(number) else { return nil }
        let scale: Double
        switch unit {
        case "KB": scale = 1e3
        case "MB": scale = 1e6
        case "GB": scale = 1e9
        case "TB": scale = 1e12
        default: scale = 1
        }
        return value * scale
    }

    private static func format(_ bytes: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
    }
}

/// Works out which package a line of a combined `brew upgrade a b c` is about, so each keeps its own progress.
///
/// Homebrew names the package in download lines (`Bottle aws-c-auth (1.2.0)`), headings (`==> Pouring aws-c-auth--1.2.0…`),
/// errors (`Error: aws-c-auth: …`) and the final `🍺 /opt/homebrew/Cellar/aws-c-auth/1.2.0` line. A line that names no
/// selected package, such as a shared dependency's, belongs to the package seen last.
struct BrewLineRouter {
    /// Package name (as Homebrew prints it) → the caller's id for it.
    private let ids: [String: String]
    private(set) var current: String?

    init(packages: [(name: String, id: String)], current: String? = nil) {
        var ids: [String: String] = [:]
        for package in packages {
            ids[package.name] = package.id
            // A tap package such as `mongodb/brew/mongodb-community` is printed by its short name.
            if let short = package.name.split(separator: "/").last { ids[String(short)] = package.id }
        }
        self.ids = ids
        self.current = current
    }

    /// The id of the package the line is about, or nil when there is none yet.
    mutating func route(_ line: String) -> String? {
        let named = Set(Self.tokens(line).compactMap { ids[$0] })
        if named.count == 1 { current = named.first }
        // A line listing several packages, such as "Fetching downloads for: a, b", says nothing about one of them.
        return named.count > 1 ? nil : current
    }

    private static let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "():,/"))

    private static func tokens(_ line: String) -> [String] {
        line.components(separatedBy: separators).flatMap { token -> [String] in
            guard !token.isEmpty else { return [] }
            // Bottle files are named `name--version.platform.bottle.tar.gz`.
            if let range = token.range(of: "--") { return [token, String(token[..<range.lowerBound])] }
            return [token]
        }
    }
}

/// Removes terminal escape sequences and splits redrawn output into lines.
enum TerminalText {
    private static let escapes = try! NSRegularExpression(pattern: #"\x1B(\[[0-9;?]*[ -/]*[@-~]|[@-_0-9=>])"#)

    static func lines(_ chunk: String) -> [String] {
        var plain = escapes.stringByReplacingMatches(in: chunk, range: NSRange(chunk.startIndex..., in: chunk), withTemplate: "")
        // The terminal echoes the end-of-input `script` sends as "^D" plus two backspaces.
        plain = plain.replacingOccurrences(of: "^D\u{8}\u{8}", with: "")
        return plain.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
            .map { $0.filter { !$0.isASCII || $0.asciiValue! >= 0x20 || $0 == "\t" } }
    }
}

// MARK: - Running a command with live output

/// Runs one command under a pseudo-terminal, so tools such as Homebrew print live progress, and streams its output.
///
/// Unlike `Shell.run`, it finishes when the command exits, even if a process it started keeps the output open,
/// and it can be stopped from another thread.
final class StreamingCommand: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var stopped = false

    var wasStopped: Bool { lock.withLock { stopped } }

    /// Blocks until the command exits and returns its exit status.
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
             extraEnvironment: [String: String] = [:], onLine: @escaping @Sendable (String) -> Void) -> Int32 {
        // `script` gives the command a terminal; `stty` gives that terminal a width, without which Homebrew hides progress.
        let inner = "stty cols 200 rows 50 2>/dev/null; exec \"$0\" \"$@\""
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null", "/bin/sh", "-c", inner, executable] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"      // the check already refreshed Homebrew
        environment["HOMEBREW_NO_ENV_HINTS"] = "1"
        // On a terminal Homebrew asks "Do you want to proceed with the upgrade? [y/n]"; nobody can answer, so it exits 1.
        environment["HOMEBREW_NO_ASK"] = "1"
        environment["TERM"] = "xterm-256color"
        // Casks that install a package ask for an administrator password; without this, sudo waits forever on the hidden terminal.
        if let askpass = Self.askpassHelper() { environment["SUDO_ASKPASS"] = askpass }
        environment.merge(extraEnvironment) { $1 }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice

        let buffer = LineBuffer(onLine: onLine)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { buffer.append(data) }
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        let started: Bool = lock.withLock {
            guard !stopped else { return false }
            do { try process.run(); return true } catch { return false }
        }
        guard started else {
            pipe.fileHandleForReading.readabilityHandler = nil
            return -1
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            onLine("Stopped: no result after \(Int(timeout / 60)) minutes.")
            stop()
            if exited.wait(timeout: .now() + 10) == .timedOut { kill(process.processIdentifier, SIGKILL); exited.wait() }
        }
        // Give the last output a moment to arrive, then stop listening even if a child still holds the pipe.
        Thread.sleep(forTimeInterval: 0.2)
        pipe.fileHandleForReading.readabilityHandler = nil
        buffer.flush()
        return process.terminationStatus
    }

    /// Stops the command and anything it started in its terminal.
    func stop() {
        lock.withLock {
            stopped = true
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            kill(-pid, SIGTERM)        // the terminal's process group
            process.terminate()
        }
    }

    /// A tiny helper that asks for the administrator password with a standard macOS dialog.
    private static func askpassHelper() -> String? {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sweep", isDirectory: true)
        let url = folder.appendingPathComponent("askpass.sh")
        let script = """
        #!/bin/sh
        exec /usr/bin/osascript -e 'text returned of (display dialog "Sweep needs your administrator password to finish updating an app." default answer "" with hidden answer with title "Sweep Updater" with icon caution)'
        """
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if (try? String(contentsOf: url, encoding: .utf8)) != script {
                try script.write(to: url, atomically: true, encoding: .utf8)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url.path
        } catch {
            return nil
        }
    }
}

/// Collects output bytes and hands over complete lines, treating carriage returns (redraws) as line ends.
private final class LineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private let onLine: @Sendable (String) -> Void

    init(onLine: @escaping @Sendable (String) -> Void) { self.onLine = onLine }

    func append(_ data: Data) {
        let text: String? = lock.withLock {
            pending.append(data)
            // Only split at a line end so a multi-byte character is never cut in half.
            guard let end = pending.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) else { return nil }
            let complete = pending[...end]
            pending = Data(pending[pending.index(after: end)...])
            return String(decoding: complete, as: UTF8.self)
        }
        if let text { TerminalText.lines(text).forEach(onLine) }
    }

    func flush() {
        let rest: Data = lock.withLock { defer { pending = Data() }; return pending }
        if !rest.isEmpty { TerminalText.lines(String(decoding: rest, as: UTF8.self)).forEach(onLine) }
    }
}
