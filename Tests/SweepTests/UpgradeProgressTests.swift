import Foundation
import Testing
@testable import Sweep

@Suite("Updater progress")
struct UpgradeProgressTests {
    @Test("strips terminal escapes and splits redraws into lines")
    func terminalText() {
        let raw = "\u{1B}[34m==>\u{1B}[0m \u{1B}[1mFetching node\u{1B}[0m\r\n\u{1B}[?25l\u{1B}[?2026h\r⠋ Bottle node (25.0)\u{1B}[K\r"
        let lines = TerminalText.lines(raw).filter { !$0.isEmpty }
        #expect(lines == ["==> Fetching node", "⠋ Bottle node (25.0)"])
    }

    @Test("reports download progress across bottles, ignoring manifests")
    func downloads() {
        var parser = BrewProgressParser()
        parser.consume("✔︎ Bottle Manifest python@3.15 (3.15.3)        Verified     36.6KB/ 36.6KB")
        #expect(parser.fraction == 0)
        parser.consume("⠲ Bottle python@3.15 (3.15.3)      ####       Downloading  10.1MB/ 20.2MB")
        #expect(abs(parser.fraction - 0.5 * BrewProgressParser.downloadShare) < 0.001)
        #expect(parser.status.hasPrefix("Downloading Bottle python@3.15 (3.15.3)"))
        parser.consume("⠲ Bottle sqlite (3.50)                     Downloading   0.0B/ 19.8MB")
        #expect(parser.fraction < 0.5 * BrewProgressParser.downloadShare + 0.001)   // never goes backwards
        parser.consume("⠲ Bottle sqlite (3.50)   ######            Downloading  19.8MB/ 19.8MB")
        parser.consume("✔︎ Bottle python@3.15 (3.15.3)               Verified     20.2MB/ 20.2MB")
        #expect(abs(parser.fraction - BrewProgressParser.downloadShare) < 0.001)
    }

    @Test("unknown sizes do not move the bar")
    func unknownSize() {
        var parser = BrewProgressParser()
        parser.consume("⠖ Bottle node (25.0)                  Downloading  12.3KB/-------")
        #expect(parser.fraction == 0)
    }

    @Test("install stages move past the download share")
    func installing() {
        var parser = BrewProgressParser()
        parser.consume("==> Upgrading 1 outdated package:")
        #expect(parser.fraction == 0)
        parser.consume("==> Pouring node--25.0.arm64_sequoia.bottle.tar.gz")
        #expect(parser.fraction == BrewProgressParser.downloadShare)
        #expect(parser.status.hasPrefix("Pouring node"))
    }

    @Test("streams output of a command and returns its status")
    func streaming() {
        final class Lines: @unchecked Sendable { let lock = NSLock(); var all: [String] = [] }
        let lines = Lines()
        let status = StreamingCommand().run("/bin/sh", ["-c", "printf 'one\\rtwo\\n'; exit 3"], timeout: 30) { line in
            lines.lock.withLock { lines.all.append(line) }
        }
        #expect(status == 3)
        #expect(lines.all.contains("one") && lines.all.contains("two"))
    }

    @Test("finishes when the command exits even if a child keeps the output open")
    func backgroundChild() {
        let start = Date()
        let status = StreamingCommand().run("/bin/sh", ["-c", "(sleep 20 &) ; echo done"], timeout: 30) { _ in }
        #expect(status == 0)
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test("routes lines of a combined upgrade to the package they name")
    func router() {
        var router = BrewLineRouter(packages: [(name: "aws-c-auth", id: "a"), (name: "awscli", id: "b"),
                                               (name: "mongodb/brew/mongodb-community", id: "m")])
        #expect(router.route("==> Fetching downloads for: aws-c-auth, awscli") == nil)
        #expect(router.route("⠲ Bottle aws-c-auth (1.2.0)   ##   Downloading 50KB/ 108KB") == "a")
        #expect(router.route("⠲ Bottle aws-c-common (1.0.7)   Downloading 1MB/ 2MB") == "a")   // a dependency stays with the last package
        #expect(router.route("==> Pouring awscli--2.43.7_1.arm64_tahoe.bottle.tar.gz") == "b")
        #expect(router.route("🍺  /opt/homebrew/Cellar/awscli/2.43.7_1: 14,000 files") == "b")
        #expect(router.route("Error: aws-c-auth: something went wrong") == "a")
        #expect(router.route("==> Upgrading mongodb-community") == "m")
    }
}
